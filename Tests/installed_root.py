#!/usr/bin/env python3
"""Verify an installed SwiftBSD login disk, then inspect it from stock FreeBSD.

Example: python3 Tests/installed_root.py --arch arm64 --fs ufs --accel hvf disk.raw
Only a private copy of the regular GPT image is ever attached to a VM.
"""

import argparse
import filecmp
import os
from pathlib import Path
import secrets
import select
import shutil
import subprocess
import struct
import sys
import zlib
import tarfile
import tempfile
import time

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "Tools/distribution"))
import boot_installed as boot
import bsdinstall as installer


UFS = r"""
fsck_ufs -fn /dev/vtbd2p2 >/tmp/check 2>&1 || { cat /tmp/check; exit 1; }
cat /tmp/check
# fsck -n may exit successfully despite declining a repair.
awk '
    /^\*\* / { if ($3 == "5") complete++; next }
    /^[0-9]+ files, [0-9]+ used, [0-9]+ free / { summary++; next }
    NF { unexpected++ }
    END { exit !(complete == 1 && summary == 1 && !unexpected) }
' /tmp/check
mount -o ro /dev/vtbd2p2 /mnt
"""
ZFS = """
kldload -n zfs
zpool import -N -f -R /mnt zroot
zfs mount zroot/ROOT/default
"""
SCRUB = """
zpool scrub -w zroot
zpool status zroot >/tmp/status
cat /tmp/status
grep -q 'state: ONLINE' /tmp/status
grep -q 'scan: scrub repaired 0B .* with 0 errors' /tmp/status
grep -q 'errors: No known data errors' /tmp/status
zpool export zroot
"""


def temporary_file(check, token):
    # Start with nonzero inline data and grow past both the 64 KiB and
    # 128 KiB inline capacities. The scratch file lives on this boot only.
    path = f"/tmp/test-{token}"
    marker = len(token) + 1  # echo includes a newline
    tail = marker + 3 * 65536
    check(f"echo {token} > {path} && /rescue/dd if=/dev/zero bs=65536 count=3 >> {path} 2>/dev/null "
          f"&& echo {token} >> {path} && /usr/bin/stat -f %z {path}", str(tail + marker))
    check(f"/rescue/dd if={path} bs={tail} skip=1 2>/dev/null", token)
    check(f"/usr/bin/truncate -s 98304 {path} && echo cut-{token} >> {path} && /usr/bin/stat -f %z {path}",
          str(98304 + 4 + marker))
    check(f"/rescue/dd if={path} bs={marker} count=1 2>/dev/null && "
          f"/rescue/dd if={path} bs=32768 skip=3 2>/dev/null", f"{token}\ncut-{token}")
    check(f"/bin/rm {path} && echo removed", "removed")


def link_checks(check, token, cold):
    folder = f"/root/links-{token}"
    if not cold:
        check(f"/bin/mkdir {folder} && (cd {folder} && /bin/mkdir sub && echo {token} > original "
              "&& /bin/ln original staged && echo replaced > sub/published "
              "&& /bin/mv -f staged sub/published && echo linked)", "linked")
        # The relative target is dangling until the symlink moves into sub.
        check(f"(cd {folder} && /bin/ln -s ../original draft && /bin/mv draft sub/symbolic "
              "&& /bin/ln -s absent dangling && /bin/rm dangling && echo moved)", "moved")
    # An EXDEV copy-and-delete fallback would lose the original inode.
    check(f"(cd {folder} && test original -ef sub/published && test ! -e staged "
          "&& test ! -L draft && test ! -L dangling && /usr/bin/readlink sub/symbolic "
          f"&& /bin/cat sub/symbolic)", f"../original\n{token}")


def swiftbsd(command, log, args, token, *, cold):
    """Log in over serial, requiring output lines distinct from echoed commands."""
    machine = b"SwiftBSD | ARM64 |" if args.arch == "arm64" else b"SwiftBSD | x86_64 |"
    driver = {"virtio": "vtbd", "ahci": "ada", "nvme": "nda"}[args.controller]
    marker = (f"Mounted /dev/{driver}0p2 on / (ufs, read/write)".encode() if args.fs == "ufs"
              else b"Mounted zroot/ROOT/default on / (zfs, read/write)")
    prompt = b"root@swiftbsd:~ # "
    result = bytearray()
    start = time.monotonic()
    with log.open("wb") as out, subprocess.Popen(
            command, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.STDOUT) as vm:
        def wait(pattern, pos=0):
            while result.find(pattern, pos) < 0:
                if time.monotonic() - start > 180 or len(result) > 4 << 20 or b"FAIL " in result:
                    raise RuntimeError(f"SwiftBSD did not reach {pattern!r}, see {log}")
                if not select.select([vm.stdout], [], [], 1)[0]:
                    continue
                data = os.read(vm.stdout.fileno(), 8192)
                if not data:
                    raise RuntimeError(f"VM stopped before {pattern!r}, see {log}")
                result.extend(data)
                out.write(data)
                out.flush()

        def send(line, until=prompt):
            pos = len(result)
            vm.stdin.write(line.encode("ascii") + b"\r")
            vm.stdin.flush()
            wait(until, pos)
            return bytes(result[pos:]).replace(b"\r", b"")

        def check(line, expected):
            # A terminal can echo the entire command. Test only the text
            # between markers printed on separate lines by the guest.
            data = send(f"echo READ-''BEGIN; {line} && echo READ-''END")
            if f"\nREAD-BEGIN\n{expected}\nREAD-END\n".encode() not in data:
                raise RuntimeError(f"Unexpected output from {line!r}, see {log}")

        try:
            wait(b"login: ")
            for expected in (machine, marker, b"IPv4 online"):
                if expected not in result:
                    raise RuntimeError(f"Missing boot marker {expected!r}, see {log}")
            if args.controller != "virtio":
                transport = b"AHCI SATA" if args.controller == "ahci" else b"NVMe"
                if transport + b" boot controller " not in result:
                    raise RuntimeError(f"Wrong storage backend, see {log}")
            send("root")
            elapsed = time.monotonic() - start
            existing, created = "/root/swiftbsd.txt", f"/root/test-{token}"
            if not cold:
                check(f"test -f {existing} && test ! -e {created} && echo ready", "ready")
                check(f"echo longer-{token} > {existing} && cat {existing}", f"longer-{token}")
                check(f"echo {token} > {existing} && cat {existing}", token)
                check(f"echo first > {created} && cat {created}", "first")
                check(f"echo {token} >> {created} && cat {created}", f"first\n{token}")
                data = send("/rescue/ping -4 -n -c 1 10.0.2.2 && echo GATEWAY-''OK")
                if b"GATEWAY-OK" not in data.splitlines() or b"bytes from 10.0.2.2" not in data:
                    raise RuntimeError(f"No reply from the QEMU gateway, see {log}")
            else:
                check(f"cat {existing}", token)
                check(f"cat {created}", f"first\n{token}")
            if args.metadata:
                if not cold:
                    check(f"/bin/chmod 0751 {created} && TZ=UTC0 /usr/bin/touch -t 202311142213.20 {created} "
                          "&& echo changed", "changed")
                check(f"/usr/bin/stat -f '%Lp %m' {created}", "751 1700000000")
                if not cold:
                    temporary_file(check, token)
            if args.links:
                link_checks(check, token, cold)
            if args.indirect:
                # Sixteen 64 KiB writes cross the direct-pointer range even
                # at the largest UFS2 block size. Place nonzero markers at
                # both ends, and verify the complete gap from FreeBSD.
                large = f"/root/bulk-{token}"
                if not cold:
                    check(f"/rescue/dd if=/dev/zero of={large} bs=65536 count=16 2>/dev/null && echo filled",
                          "filled")
                    check(f"/rescue/dd if={existing} of={large} conv=notrunc 2>/dev/null && "
                          f"echo {token} >> {large} && echo marked", "marked")
                check(f"/rescue/dd if={large} bs=65536 skip=16 2>/dev/null", token)
            if args.directories:
                folder = f"/root/dir-{token}"
                if not cold:
                    check(f"/rescue/mkdir {folder} && echo created", "created")
                    check(f"(cd {folder} && echo old > draft && /rescue/mv draft final && cat final)", "old")
                    check(f"(cd {folder} && echo {token} > draft && /rescue/mv -f draft final && cat final)", token)
                    check(f"(cd {folder} && /rescue/mkdir empty && /rescue/rmdir empty && echo removed)", "removed")
                    check(f"(cd {folder} && echo gone > extra && /rescue/rm extra && echo removed)", "removed")
                check(f"cat {folder}/final", token)
                for leaf in ("draft", "extra", "empty"):
                    check(f"test ! -e {folder}/{leaf} && echo absent", "absent")
            if cold:
                # Allocate again after reopening the volume. On ZFS this must
                # skip object IDs used by previous, still-unreplayed intents.
                second = f"{created}-cold"
                check(f"test ! -e {second} && echo again > {second} && cat {second}", "again")
            send("/sbin/reboot -pq", b"System halted")
            if vm.wait(timeout=20):
                raise RuntimeError(f"Shutdown failed, see {log}")
        finally:
            if vm.poll() is None:
                vm.kill()
    print(f"{'Cold read' if cold else 'Write and gateway'} passed, login in {elapsed:.2f}s", flush=True)


def refuse_mismatched_gpt(command, log, original, disk):
    """Boot a disposable copy with two individually valid, conflicting GPTs."""
    with disk.open("r+b") as image:
        image.seek(-512, os.SEEK_END)
        sector = image.read(512)
        if sector[:8] != b"EFI PART" or struct.unpack_from("<I", sector, 12)[0] != 92:
            raise RuntimeError("Expected a 92-byte backup GPT header")
        other = bytearray(sector)
        other[56] ^= 1  # Change only the disk GUID, then repair the header CRC.
        struct.pack_into("<I", other, 16, 0)
        struct.pack_into("<I", other, 16, zlib.crc32(other[:92]))
        image.seek(-512, os.SEEK_END)
        image.write(other)
    with log.open("wb") as out, subprocess.Popen(
            command, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT) as vm:
        result = bytearray()
        start = time.monotonic()
        try:
            while b"login: " not in result:
                if time.monotonic() - start > 180 or len(result) > 4 << 20:
                    raise RuntimeError(f"Expected a fallback login, see {log}")
                if not select.select([vm.stdout], [], [], 1)[0]:
                    continue
                data = os.read(vm.stdout.fileno(), 8192)
                if not data:
                    raise RuntimeError(f"Unexpected VM exit, see {log}")
                result.extend(data)
                out.write(data)
            if (b"block: invalid root disk GPT" not in result or
                    b"FreeBSD base mounted read-only" not in result or b", read/write)" in result):
                raise RuntimeError(f"Conflicting partition maps did not disable writes, see {log}")
        finally:
            if vm.poll() is None:
                vm.terminate()
                try:
                    vm.wait(timeout=10)
                except subprocess.TimeoutExpired:
                    vm.kill()
                    vm.wait()
    with disk.open("r+b") as image:
        image.seek(-512, os.SEEK_END)
        if image.read(512) != other:
            raise RuntimeError("Guest modified the backup GPT")
        image.seek(-512, os.SEEK_END)
        image.write(sector)
    if not filecmp.cmp(original, disk, shallow=False):
        raise RuntimeError("Guest modified a disk with conflicting GPT copies")
    print("Rejected mismatched GPT and verified disk unchanged", flush=True)


def freebsd(work, disk, log, args, runtime, media, token):
    script = "set -eu\n" + (UFS if args.fs == "ufs" else ZFS)
    script += f"""
cmp /tmp/existing /mnt/root/swiftbsd.txt
cmp /tmp/created /mnt/root/test-{token}
cmp /tmp/second /mnt/root/test-{token}-cold
"""
    if args.metadata:
        script += f"""
attributes=$(/usr/bin/stat -f '%Lp %m' /mnt/root/test-{token})
echo "Installed mode and mtime $attributes"
test "$attributes" = '751 1700000000'
"""
    if args.indirect:
        script += f"cmp /tmp/bulk /mnt/root/bulk-{token}\n"
    if args.links:
        script += f"""
(
    cd /mnt/root/links-{token}
    test original -ef sub/published
    test "$(stat -f %l original)" = 2
    test "$(readlink sub/symbolic)" = ../original
    cmp /tmp/existing sub/symbolic
    test ! -e staged && test ! -L draft && test ! -L dangling
)
"""
    if args.directories:
        script += f"""
cmp /tmp/existing /mnt/root/dir-{token}/final
for leaf in draft extra empty; do test ! -e "/mnt/root/dir-{token}/$leaf"; done
"""
    script += "echo CONTENTS-MATCH\n"
    script += "umount /mnt\n" if args.fs == "ufs" else SCRUB
    script += "echo REFERENCE-DONE\n"
    payload = work / "verify.tar"
    with tarfile.open(payload, "x") as archive:
        installer.add(archive, "run.sh", script.encode("ascii"))
        installer.add(archive, "existing", f"{token}\n".encode("ascii"))
        installer.add(archive, "created", f"first\n{token}\n".encode("ascii"))
        installer.add(archive, "second", b"again\n")
        if args.indirect:
            marker = f"{token}\n".encode("ascii")
            installer.add(archive, "bulk", marker.ljust(1 << 20, b"\0") + marker)
    qemu, firmware, accel = runtime
    cmd = installer.reference.command(args.arch, qemu, firmware, media, payload, accel, memory_mib=3072)
    cmd += ["-drive", f"file={disk},if=virtio,format=raw"]
    data = installer.reference.run(args.arch, cmd, log)
    if b"CONTENTS-MATCH" not in data.splitlines():
        raise RuntimeError(f"Missing independent content check, see {log}")
    check = "fsck_ufs" if args.fs == "ufs" else "ZFS import and scrub"
    print(f"FreeBSD {args.arch} {check} and exact file comparisons passed")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--arch", choices=("arm64", "amd64"), required=True)
    parser.add_argument("--fs", choices=("ufs", "zfs"), required=True)
    parser.add_argument("--accel", choices=("hvf", "tcg"))
    parser.add_argument("--controller", choices=("virtio", "ahci", "nvme"), default="virtio")
    parser.add_argument("--check-refusal", action="store_true",
                        help="also verify fallback and no disk changes with a conflicting backup GPT")
    parser.add_argument("--indirect", action="store_true",
                        help="write and verify a 1 MiB file crossing the UFS2 direct block limit")
    parser.add_argument("--directories", action="store_true",
                        help="exercise native directory operations and verify their contents after reboot")
    parser.add_argument("--links", action="store_true",
                        help="verify native hard links, symlinks and cross-directory replacement after reboot")
    parser.add_argument("--metadata", action="store_true",
                        help="verify chmod and touch after reboot and from FreeBSD, plus large /tmp writes and truncation")
    parser.add_argument("--fetch", action="store_true", help="fetch pinned FreeBSD media if missing")
    parser.add_argument("image", type=Path)
    args = parser.parse_args()
    image = args.image.expanduser().resolve(strict=True)
    if boot.disk_format(image) != "raw":
        raise ValueError("Expected a raw GPT disk from bsdinstall")
    runtime = boot.runtime(args.arch, firmware=os.getenv("QEMU_FIRMWARE"), accel=args.accel)
    cache = installer.reference.CACHE
    cache.mkdir(parents=True, exist_ok=True)
    token = secrets.token_hex(4)
    logs = ROOT / ".build/installed-root" / f"{args.arch}-{args.fs}-{token}"
    logs.mkdir(parents=True)
    print(f"Installed {args.arch} {args.fs} test logs in {logs}", flush=True)
    with tempfile.TemporaryDirectory(dir=cache) as directory:
        work = Path(directory)
        media = installer.reference.media(args.arch, args.fetch, work)
        disk = work / "installed.raw"
        # Clone on APFS to avoid copying a multi-GiB sparse file.
        if sys.platform == "darwin":
            subprocess.run(["cp", "-c", image, disk], check=True)
        else:
            shutil.copyfile(image, disk)
        if disk.samefile(image):
            raise ValueError("The disposable disk must be distinct from the input")
        disk.chmod(0o600)
        qemu, firmware, accel = runtime
        cmd = boot.boot_command(args.arch, qemu, firmware, disk, accel, network=True, writable=True,
                                controller=args.controller)
        if args.check_refusal:
            refuse_mismatched_gpt(cmd, logs / "refusal.log", image, disk)
        swiftbsd(cmd, logs / "write.log", args, token, cold=False)
        swiftbsd(cmd, logs / "cold.log", args, token, cold=True)
        freebsd(work, disk, logs / "freebsd.log", args, runtime, media, token)


if __name__ == "__main__":
    try:
        main()
    except (ValueError, OSError, RuntimeError, subprocess.SubprocessError) as error:
        sys.exit(str(error))
