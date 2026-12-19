#!/usr/bin/env python3
"""Exercise more than 8,192 live UFS names through the installed kernel.

Use an installed UFS2 text login disk. Stock FreeBSD seeds a disposable
copy by default. With --create SwiftBSD creates all the names as well.

    python3 Tests/native_entries.py --arch arm64 --create disk.raw
"""

import argparse
import os
from pathlib import Path
import secrets
import select
import shutil
import subprocess
import sys
import tarfile
import tempfile
import time

from installed_root import ROOT, UFS, boot, installer


POPULATE = """
d=0
while [ "$d" -lt 65 ]; do
    mkdir "d$d"
    i=0
    while [ "$i" -lt 128 ]; do
        : > "d$d/f$i"
        i=$((i+1))
    done
    d=$((d+1))
done
"""

# Force every name through the native directory walker before modifying
# the last group, deleting and reusing a slot, and creating new entries.
# Checks are repeated by a new QEMU process and by FreeBSD.
WALK = """
n=0
for d in d*; do
    set -- "$d"/f*
    test "$#" -eq 128
    n=$((n+$#))
done
test "$n" -eq 8320
d=0
while [ "$d" -lt 65 ]; do
    i=0
    while [ "$i" -lt 128 ]; do
        test -f "d$d/f$i"
        i=$((i+1))
    done
    d=$((d+1))
done
"""

# One byte at 32 GiB must not be charged as 32 GiB of disk allocation.
# FreeBSD tail opens a named file via Casper and receives the descriptor
# over a Unix socket, so this also checks descriptor passing at login.
SPARSE = """
test "$(stat -f %z sparse)" = 34359738369
test "$(tail -c 1 sparse)" = X
blocks=$(stat -f %b sparse)
test "$blocks" -gt 0
test "$blocks" -lt 2048
test "$blocks" = "$(cat sparse.blocks)"
"""


def stock(args, work, log, media, runtime, token, *, prepare):
    folder = f"/mnt/root/entries-{token}"
    script = "set -eu\n"
    if prepare:
        script += UFS.replace("mount -o ro ", "mount -o rw ")
        script += f"mkdir {folder}\ncd {folder}\ncp /tmp/probe.sh probe.sh\n"
        if not args.create:
            script += POPULATE
    else:
        script += UFS + f"cd {folder}\n" + WALK + SPARSE
        script += f"""
test "$(cat d64/f127)" = {token}
test "$(cat d1/f1)" = reused
test "$(cat published)" = {token}
test "$(cat cold)" = persisted
test ! -e pending
"""
    script += "cd /\nsync\numount /mnt\necho ENTRIES-OK\necho REFERENCE-DONE\n"
    archive = work / ("seed.tar" if prepare else "verify.tar")
    with tarfile.open(archive, "x") as payload:
        installer.add(payload, "run.sh", script.encode("ascii"))
        if prepare:
            probe = "set -eu\nphase=$1\n"
            if args.create:
                probe += 'if [ "$phase" = write ]; then\n' + POPULATE + "fi\n"
            probe += WALK + f"""
if [ "$phase" = write ]; then
    echo {token} >d64/f127
    rm d1/f1
    echo reused >d1/f1
    echo {token} >pending
    mv pending published
    printf X | /rescue/dd of=sparse bs=1 count=1 seek=34359738368 conv=notrunc status=none
    sync
    stat -f %b sparse >sparse.blocks
else
    echo persisted >cold
fi
test "$(cat d64/f127)" = {token}
test "$(cat d1/f1)" = reused
test "$(cat published)" = {token}
test ! -e pending
{SPARSE}
sync
echo ENTRIES-$n-$phase-{token}
"""
            installer.add(payload, "probe.sh", probe.encode("ascii"))
    qemu, firmware, accel = runtime
    cmd = installer.reference.command(args.arch, qemu, firmware, media, archive, accel, memory_mib=3072)
    cmd += ["-drive", f"file={work / 'installed.raw'},if=virtio,format=raw"]
    output = installer.reference.run(args.arch, cmd, log)
    if b"ENTRIES-OK" not in output.splitlines():
        raise RuntimeError(f"Stock FreeBSD check failed, see {log}")


def swiftbsd(cmd, log, arch, token, phase):
    """Require proof from the shell script itself, independently of command echo."""
    start = time.monotonic()
    data = bytearray()
    with log.open("xb") as out, subprocess.Popen(
            cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.STDOUT) as vm:
        def wait(marker, offset=0):
            while data.find(marker, offset) < 0:
                if time.monotonic() - start > 600 or len(data) > 4 << 20 or b"FAIL " in data:
                    raise RuntimeError(f"Missing {marker!r}, see {log}")
                if not select.select([vm.stdout], [], [], 1)[0]:
                    continue
                part = os.read(vm.stdout.fileno(), 8192)
                if not part:
                    raise RuntimeError(f"VM exited before {marker!r}, see {log}")
                data.extend(part)
                out.write(part)
                out.flush()

        def send(line, until=b"root@swiftbsd:~ # "):
            offset = len(data)
            vm.stdin.write(line.encode("ascii") + b"\r")
            vm.stdin.flush()
            wait(until, offset)
            return bytes(data[offset:]).splitlines()

        try:
            wait(b"login: ")
            machine = b"SwiftBSD | ARM64 |" if arch == "arm64" else b"SwiftBSD | x86_64 |"
            if machine not in data or b"Mounted /dev/vtbd0p2 on / (ufs, read/write)" not in data:
                raise RuntimeError(f"Expected a writable SwiftBSD UFS mount, see {log}")
            send("root")
            tick = time.monotonic()
            lines = send(f"(cd /root/entries-{token} && /bin/sh probe.sh {phase})")
            if f"ENTRIES-8320-{phase}-{token}".encode() not in lines:
                raise RuntimeError(f"SwiftBSD entry check failed, see {log}")
            print(f"{arch} {phase} checked 8320 entries in {time.monotonic()-tick:.2f}s", flush=True)
            send("/sbin/reboot -pq", b"System halted")
            if vm.wait(timeout=20):
                raise RuntimeError(f"Shutdown failed, see {log}")
        finally:
            if vm.poll() is None:
                vm.kill()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--arch", choices=("amd64", "arm64"), required=True)
    parser.add_argument("--accel", choices=("hvf", "tcg"))
    parser.add_argument("--fetch", action="store_true")
    parser.add_argument("--create", action="store_true", help="create all 8320 files on the first SwiftBSD boot")
    parser.add_argument("image", type=Path)
    args = parser.parse_args()
    source = args.image.expanduser().resolve(strict=True)
    if boot.disk_format(source) != "raw":
        raise ValueError("Expected an installed raw image")
    runtime = boot.runtime(args.arch, firmware=os.getenv("QEMU_FIRMWARE"), accel=args.accel)
    cache = installer.reference.CACHE
    cache.mkdir(parents=True, exist_ok=True)
    token = secrets.token_hex(6)
    logs = ROOT / ".build/installed-root" / f"{args.arch}-entries-{token}"
    logs.mkdir(parents=True)
    print(f"Logs in {logs}", flush=True)
    with tempfile.TemporaryDirectory(dir=cache) as directory:
        work = Path(directory)
        media = installer.reference.media(args.arch, args.fetch, work)
        disk = work / "installed.raw"
        if sys.platform == "darwin":
            subprocess.run(["cp", "-c", source, disk], check=True)
        else:
            shutil.copyfile(source, disk)
        if source.samefile(disk):
            raise ValueError("Expected a private image")
        disk.chmod(0o600)
        stock(args, work, logs / "prepare.log", media, runtime, token, prepare=True)
        qemu, firmware, accel = runtime
        cmd = boot.boot_command(args.arch, qemu, firmware, disk, accel, writable=True)
        for phase in ("write", "cold"):
            swiftbsd(cmd, logs / f"{phase}.log", args.arch, token, phase)
        stock(args, work, logs / "verify.log", media, runtime, token, prepare=False)
    print(f"FreeBSD {args.arch} fsck_ufs and entry checks passed")


if __name__ == "__main__":
    try:
        main()
    except (ValueError, OSError, RuntimeError, subprocess.SubprocessError) as exc:
        sys.exit(str(exc))
