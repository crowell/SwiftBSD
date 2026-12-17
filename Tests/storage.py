"""Cold boot different CPUs against the same disposable serial-numbered drive."""
from pathlib import Path
import os
import select
import struct
import subprocess
import sys
import tempfile
import time
import zlib


def boot(args, disk, commands, *required, online=True):
    cmd = [arg.replace("@DISK@", str(disk)) for arg in args]
    with subprocess.Popen(cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          stderr=subprocess.STDOUT) as p:
        output = bytearray()
        sent = False
        deadline = time.monotonic() + 120
        try:
            while time.monotonic() < deadline:
                if not select.select([p.stdout], [], [], 1)[0]:
                    continue
                data = os.read(p.stdout.fileno(), 4096)
                if not data:
                    break
                output.extend(data.replace(b"\r", b""))
                if b"FAIL " in output or len(output) > 100000:
                    break
                if not sent and b"RETURN for /bin/sh:" in output:
                    sent = True
                    p.stdin.write(("\n" + commands + "\n/sbin/reboot -pq\n").encode())
                    p.stdin.flush()
            else:
                sys.exit("Guest timed out")
            if p.wait(timeout=3) or not sent:
                sys.exit("Guest did not boot")
        finally:
            if p.poll() is None:
                p.kill()
            sys.stdout.buffer.write(output)
            sys.stdout.buffer.flush()
    lines = output.decode(errors="replace").splitlines()
    mount = "Mounted /data on virtio-blk" if online else "Data disk unavailable or invalid, /data offline"
    for line in (mount, "System halted", *required):
        if line not in lines:
            sys.exit(f"Missing output {line!r}")


def initialize(disk, valid=True):
    p = subprocess.run([sys.executable, "Tools/data-disk.py", disk])
    if (p.returncode == 0) != valid:
        sys.exit(f"Unexpected disk initialization result for {disk}")


split = sys.argv.index("--amd64")
arm = sys.argv[1:split]
amd = sys.argv[split + 1:]
with tempfile.TemporaryDirectory(dir=".build") as tmp:
    disk = Path(tmp, "test.raw")
    initialize(disk)
    boot(arm, disk, """mount
mkdir /data/project
echo created-by-arm64 > /data/project/one
chmod 600 /data/project/one
mv /data/project/one /data/project/two
echo volatile > /tmp/not-on-disk
sync""", "/dev/vtbd0 on /data (swiftbsd, local, noexec, nosuid)")
    before = disk.read_bytes()
    initialize(disk)
    if disk.read_bytes() != before:
        sys.exit("Disk initializer overwrote a previous installation")
    boot(amd, disk, """cd /data/project && pwd
test ! -e /tmp/not-on-disk && test ! -e one && echo separate-ok
stat -f '%Lp' two
cat two
echo written-by-amd64 >> two
dd if=/dev/zero of=block bs=65536 count=1
sync""", "/data/project", "separate-ok", "600", "created-by-arm64")
    boot(arm, disk, """cd /data/project
cat two
stat -f '%z' block
rm block
mv two final
sync""", "created-by-arm64", "written-by-amd64", "65536")

    # Damage a byte of the latest generation. The previous commit must
    # have removed the block but still have the original filename.
    with disk.open("r+b") as raw:
        def snapshot(sector):
            raw.seek(sector * 512)
            tag, gen, crc, check = struct.unpack("<8sQQQ", raw.read(32))
            raw.seek(sector * 512)
            if tag != b"SBSDBNK1" or zlib.crc32(raw.read(24)) != check:
                sys.exit("Header corrupt before fault injection")
            raw.seek((sector + 1) * 512)
            if zlib.crc32(raw.read(96 * 512)) != crc:
                sys.exit("Invalid directory CRC")
            return (gen, sector)
        newer = max(snapshot(1), snapshot(16385))[1]
        raw.seek((newer + 1) * 512)
        raw.write(b"\xff")
    initialize(disk)  # Host validator accepts the surviving generation too.
    boot(amd, disk, """cd /data/project
test ! -e final && test ! -e block && echo recovered
cat two""", "recovered", "created-by-arm64", "written-by-amd64")

    with disk.open("r+b") as raw:
        for sector in (1, 16385):
            raw.seek(sector * 512)
            raw.write(b"broken")
    damaged = disk.read_bytes()
    initialize(disk, valid=False)
    if disk.read_bytes() != damaged:
        sys.exit("Damaged snapshots were overwritten")
    with disk.open("r+b") as raw:
        raw.write(b"unknown disk")
    before = disk.read_bytes()
    initialize(disk, valid=False)
    boot(arm, disk, "test ! -e /data && echo refused", "refused", online=False)
    if disk.read_bytes() != before:
        sys.exit("Unrecognized media was modified")
print("Cross-architecture persistence and recovery passed")
