#!/usr/bin/env python3
"""Check Swift ZIL writes and recovery with stock FreeBSD 15.2 boots."""

import argparse
import hashlib
import io
import os
from pathlib import Path
import runpy
import shutil
import subprocess
import tarfile
import tempfile

ROOT = Path(__file__).resolve().parents[1]
REFERENCE = runpy.run_path(str(ROOT / "Tools/abi/reference.py"))
WORK = ROOT / ".build/zfsrw"

# All boots use installer snapshots and read-only tar payloads. vtbd2-5
# are new sparse files in a temporary directory owned by this test.
CREATE = """set -eu
kldload -n zfs
zpool create -o cachefile=none -o ashift=12 -O normalization=formC -m none swiftnorm /dev/vtbd3
zpool export swiftnorm
zpool create -o cachefile=none -o ashift=12 -O casesensitivity=insensitive -m none swiftcase /dev/vtbd4
zpool export swiftcase
zpool create -o cachefile=none -o ashift=12 -O utf8only=on -m none swiftvalid /dev/vtbd5
zpool export swiftvalid
zpool create -o cachefile=none -o ashift=12 -O compression=lz4 -m none swiftwrite /dev/vtbd2
zfs create swiftwrite/ROOT
zfs create -o mountpoint=/tmp/test swiftwrite/ROOT/default
zpool set bootfs=swiftwrite/ROOT/default swiftwrite
mkdir /tmp/test/root
mkdir /tmp/test/root/empty /tmp/test/root/static
echo static > /tmp/test/root/static/inner
echo first > /tmp/test/root/first
echo second > /tmp/test/root/second
echo obsolete > /tmp/test/root/obsolete
echo original > /tmp/test/root/protected
mkdir /tmp/test/root/locked
chflags schg /tmp/test/root/protected /tmp/test/root/locked
echo seed > /tmp/test/root/源
echo sample > /tmp/test/root/swiftbsd.txt
fsync /tmp/test/root/swiftbsd.txt
zpool export swiftwrite
echo REFERENCE-DONE
""".encode()

digest = hashlib.sha256()
chunk = bytes((i ^ (i >> 8) ^ (i >> 15)) & 255 for i in range(131072))
for _ in range(2049):
    digest.update(chunk)

CHECK_POOL = b"""zpool scrub -w swiftwrite
zpool status swiftwrite
zpool export swiftwrite
zdb -e -bc swiftwrite
echo REFERENCE-DONE
"""

# One whole eight-record request and two good records in the next one.
# Five later records reached disk beyond the interrupted third block.
prefix_digest = hashlib.sha256(chunk[:10 * (8192 - 376)]).hexdigest()
INTERRUPTED = f"""set -eu
kldload -n zfs
zpool import -N swiftwrite
zfs mount swiftwrite/ROOT/default
test "$(sha256 -q /tmp/test/root/swiftbsd.txt)" = {prefix_digest}
""".encode() + CHECK_POOL

CHECK = """set -eu
kldload -n zfs
zpool import -N swiftwrite
zfs mount swiftwrite/ROOT/default
test "$(stat -f '%a %m %Lp %u %g' /tmp/test/root/timestamps)" = "1600000000 1700000000 640 38 44"
for entry in swiftbsd.txt dir dir/alias; do
    test "$(stat -f '%m' "/tmp/test/root/$entry")" = 1650000000
done
test "$(cat /tmp/test/root/protected)" = "original"
test ! -e /tmp/test/root/locked/child
test "$(cat /tmp/test/root/created.txt)" = "SwiftBSD created twice"
test "$(cat /tmp/test/root/swiftbsd.txt)" = "SwiftBSD ZFS"
test "$(stat -f '%z %Lp' /tmp/test/root/created.txt)" = "23 644"
test "$(stat -f '%z' /tmp/test/root/swiftbsd.txt)" = "13"
test ! -e /tmp/test/root/源
test "$(cat /tmp/test/root/資料/参照)" = seed
test "$(readlink /tmp/test/root/資料/参照)" = 移動
test "$(stat -f '%i %l' /tmp/test/root/資料/📚)" = "$(stat -f '%i' /tmp/test/root/資料/移動) 2"
for name in café cafe\u0301 CAFÉ LONG_NAME; do
    test "$(cat "/tmp/test/root/資料/$name")" = "$name"
done
test ! -e /tmp/test/root/obsolete
test ! -e /tmp/test/root/first
test ! -e /tmp/test/root/empty
test "$(cat /tmp/test/root/second)" = staged
test "$(cat /tmp/test/root/third)" = first
test "$(cat /tmp/test/root/dir/file)" = replacement
test "$(cat /tmp/test/root/hard)" = linked
test "$(stat -f '%i %l' /tmp/test/root/hard)" = "$(stat -f '%i' /tmp/test/root/linked) 2"
test ! -e /tmp/test/root/scratch
test ! -e /tmp/test/root/another
test ! -e /tmp/test/root/static
test ! -e /tmp/test/root/tree
test ! -e /tmp/test/root/cross
test "$(cat /tmp/test/root/envelope/static/inner)" = static
test "$(cat /tmp/test/root/envelope/child/leaf)" = moved
test "$(stat -f '%l' /tmp/test/root/envelope)" = 4
test "$(stat -f '%z' /tmp/test/root/long)" = 1023
test "$(readlink /tmp/test/root/dir/alias)" = "../created.txt"
test "$(cat /tmp/test/root/dir/alias)" = "SwiftBSD created twice"
test ! -L /tmp/test/root/dir/intermediate
test "$(stat -f '%Mp%Lp %u %g' /tmp/test/root/dir)" = "1770 0 8"
test "$(stat -f '%Lp %u %g' /tmp/test/root/dir/file)" = "640 11 22"
test "$(stat -f '%Lp %u %g' /tmp/test/root/swiftbsd.txt)" = "750 38 44"
for i in $(jot 40 0); do
    test "$(cat /tmp/test/root/name-$i)" = "/root/name-$i"
done
test "$(sha256 -q /tmp/test/root/catalogue)" = EXPECTED_SHA256
""".replace("LONG_NAME", "界" * 85).replace("EXPECTED_SHA256", digest.hexdigest()).encode() + CHECK_POOL


LEGACY = "e5a79dc7d7e943819b6e00336338dfb922ca46a8"
large_digest = hashlib.sha256((bytes(range(256)) * 4096)[1:-2] + b"A" * 32768).hexdigest()
LARGE = f"""set -eu
kldload -n zfs
zpool import -N swiftwrite
zfs mount swiftwrite/ROOT/default
cd /tmp/test/root
test "$(sha256 -q swiftbsd-legacy)" = {large_digest}
test "$(stat -f '%i %l' large-target)" = "$(stat -f '%i' swiftbsd-legacy) 2"
test ! -e large-link
cd /
""".encode() + CHECK_POOL

ROTATED = b"""set -eu
kldload -n zfs
zpool import -N swiftwrite
zfs mount swiftwrite/ROOT/default
test "$(cat /tmp/test/root/live)" = 'done-3-ok!'
test ! -e /tmp/test/root/gone
""" + CHECK_POOL


# Force a new log head on the mounted dataset before exporting. No
# changes to the previous chain are attempted by SwiftBSD.
RETIRE = CHECK.replace(b"zpool export swiftwrite", b"""tmp="$(mktemp /tmp/test/root/.log.XXXXXX)"
echo allocate > "$tmp"
fsync "$tmp"
rm "$tmp"
zpool export swiftwrite""")
FINAL = CHECK.replace(b'/root/hard)" = linked', b'/root/hard)" = update')
FINAL = FINAL.replace(b"zpool export swiftwrite", b"""test "$(stat -f '%Lp' /tmp/test/root/linked)" = 640
test ! -e /tmp/test/root/temporary-alias
test "$(cat /tmp/test/root/generation)" = next
zpool export swiftwrite""")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("cpu", choices=REFERENCE["RELEASE"])
    parser.add_argument("--fetch", action="store_true")
    scenario = parser.add_mutually_exclusive_group()
    scenario.add_argument("--large-log", action="store_true",
                          help="extend an e5a79dc log across 1,048,575 records (needs Git history and 10 GiB free)")
    scenario.add_argument("--rotation", action="store_true",
                          help="exercise experimental sector-atomic log rotation on a scratch pool")
    scenario.add_argument("--interruption", choices=("gap", "torn"), nargs="?", const="gap",
                        help="run a focused crash replay, scrub and space map check")
    parser.add_argument("--accel", choices=("tcg", "hvf", "auto"), default="auto")
    args = parser.parse_args()
    qemu = shutil.which("qemu-system-aarch64" if args.cpu == "arm64" else "qemu-system-x86_64")
    if not qemu:
        raise ValueError("Install the matching QEMU emulator")
    firmware = Path(os.getenv("QEMU_FIRMWARE", Path(qemu).resolve().parents[1] / "share/qemu"))
    REFERENCE["CACHE"].mkdir(parents=True, exist_ok=True)
    WORK.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=WORK) as temp:
        directory = Path(temp)
        media = REFERENCE["media"](args.cpu, args.fetch, directory)
        names = ("swiftwrite.img", "normalized.img", "insensitive.img", "utf8only.img")
        disks = [directory / name for name in names]
        for disk in disks:
            with disk.open("xb") as output:
                output.truncate((32 if args.large_log and disk == disks[0] else 4) << 30)
        tool = directory / "test"
        compiler = [os.getenv("HOST_SWIFTC", "swiftc"), "-swift-version", "6", "-O",
                    "-strict-memory-safety", "-warnings-as-errors", "-parse-as-library",
                    "-module-cache-path", directory / "cache"]
        sources = sorted((ROOT / "Kernel").glob("ZFS*.swift"))
        test = ROOT / "Tests" / ("ZFSRotationTests.swift" if args.rotation else "ZFSWriteTests.swift")
        if args.large_log:
            # Build the old writer from the pinned local commit. Never
            # change the current checkout or require a remote fetch.
            test = ROOT / "Tests/ZFSLargeLogTests.swift"
            old_sources = []
            for name in ("ZFS", "ZFSBlock", "ZFSIntent", "ZFSNode", "ZFSVdev"):
                path = directory / (name + ".swift")
                path.write_bytes(subprocess.check_output(
                    ["git", "show", f"{LEGACY}:Kernel/{path.name}"], cwd=ROOT))
                old_sources.append(path)
            subprocess.run([*compiler, *old_sources, test, "-o", directory / "old"], check=True)
        if args.rotation:
            compiler.append("-DZFS_ROTATION_TESTS")
        subprocess.run([*compiler, *sources, test, "-o", tool], check=True)

        def boot(action, data):
            payload = directory / "payload.tar"
            with tarfile.open(payload, "w") as tar:
                entry = tarfile.TarInfo("run.sh")
                entry.size = len(data)
                tar.addfile(entry, io.BytesIO(data))
            argv = REFERENCE["command"](args.cpu, qemu, firmware, media, payload,
                                        args.accel, memory_mib=2048)
            for disk in disks if action == "create" else disks[:1]:
                argv += ["-drive", f"file={disk},if=virtio,format=raw"]
            options = {"timeout": 1500} if args.large_log else {}
            return REFERENCE["run"](args.cpu, argv, WORK / f"{args.cpu}-{action}.log", **options)

        def verify(stage, script):
            log = boot(stage, script)
            for marker in (b"scrub repaired 0B", b"with 0 errors", b"errors: No known data errors",
                           b"No leaks (block sum matches space maps exactly)"):
                if marker not in log:
                    raise RuntimeError(f"FreeBSD {stage} missing {marker!r}")

        boot("create", CREATE)
        if args.large_log:
            subprocess.run([directory / "old", "generate"], cwd=directory, check=True)
            subprocess.run([tool, "extend"], cwd=directory, check=True)
            verify("legacy", LARGE)
            print(f"FreeBSD {args.cpu} large log replay, SHA256, hard link, scrub and space maps passed")
            return
        if args.rotation:
            subprocess.run([tool], cwd=directory, check=True)
            verify("rotation", ROTATED)
            print(f"FreeBSD {args.cpu} rotated-chain replay, scrub and space maps passed")
            return
        if args.interruption:
            subprocess.run([tool, args.interruption], cwd=directory, check=True)
            verify(args.interruption, INTERRUPTED)
            print(f"FreeBSD {args.cpu} {args.interruption} replay, exact prefix, scrub and space maps passed")
            return

        subprocess.run([tool, "write"], cwd=directory, check=True)
        for stage, script in (("retire", RETIRE), ("check", FINAL)):
            verify(stage, script)
            if stage == "retire":
                subprocess.run([tool, stage], cwd=directory, check=True)
        subprocess.run([tool, "verify"], cwd=directory, check=True)
        print(f"FreeBSD {args.cpu} replay, scrub, space maps and Swift re-open passed")


if __name__ == "__main__":
    main()
