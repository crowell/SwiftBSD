#!/usr/bin/env python3
"""Check the Swift ZFS reader against a pool made by FreeBSD in a disposable VM."""

import argparse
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
CACHE = REFERENCE["CACHE"]

# vtbd0 is a snapshot of the installer, vtbd1 a read-only tar, vtbd2 and
# vtbd3 are new sparse files. No passthrough devices or network.
SCRIPT = b"""set -eu
kldload -n zfs
mkdir /tmp/pool
zpool create -o cachefile=none -o ashift=12 -O compression=lz4 -m /tmp/pool swiftfixture /dev/vtbd2
cd /tmp/pool
mkdir boot
echo 'SwiftBSD on FreeBSD ZFS' > boot/marker
cp /tmp/sample boot/data
ln -s data boot/link
dd if=/tmp/sample of=boot/sparse bs=131072 count=1 seek=1
zfs set compression=off swiftfixture
cp /tmp/sample boot/raw
touch boot/empty
cp /tmp/sample boot/a-name-long-enough-to-force-a-fat-zap-directory-on-disk
zpool sync swiftfixture
for file in boot/empty boot/sparse boot/data boot/raw; do
    stat -f 'ALLOCATION /%N %z %b' "$file"
done
cd /
zpool export swiftfixture
zpool create -o cachefile=none -o ashift=9 -m none other /dev/vtbd3
zfs create other/ROOT
zfs create -o mountpoint=/tmp/pool -o checksum=sha256 other/ROOT/default
zpool set bootfs=other/ROOT/default other
cp /tmp/sample /tmp/pool/sample
zpool export other
echo REFERENCE-DONE
"""


def fixture(cpu, work, fetch, accel):
    qemu = shutil.which("qemu-system-aarch64" if cpu == "arm64" else "qemu-system-x86_64")
    if not qemu:
        raise ValueError("Install the matching QEMU emulator")
    firmware = Path(os.getenv("QEMU_FIRMWARE", Path(qemu).resolve().parents[1] / "share/qemu"))
    disk = REFERENCE["media"](cpu, fetch, work)
    path = work / "payload.tar"
    sample = bytes(range(251)) * 2141
    with tarfile.open(path, "w") as tar:
        for name, data in (("run.sh", SCRIPT), ("sample", sample)):
            info = tarfile.TarInfo(name)
            info.size = len(data)
            tar.addfile(info, io.BytesIO(data))
    volumes = [work / "pool.img", work / "nested.img"]
    argv = REFERENCE["command"](cpu, qemu, firmware, disk, path, accel, memory_mib=2048)
    for volume in volumes:
        with volume.open("xb") as out:
            out.truncate(128 << 20)
        argv += ["-drive", f"file={volume},if=virtio,format=raw"]
    output = REFERENCE["run"](cpu, argv, CACHE / f"zfs-{cpu}.log")
    return volumes, [line for line in output.splitlines() if line.startswith(b"ALLOCATION ")]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("cpu", choices=REFERENCE["RELEASE"])
    parser.add_argument("--fetch", action="store_true")
    parser.add_argument("--accel", choices=("tcg", "hvf", "auto"), default="auto")
    args = parser.parse_args()
    CACHE.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=CACHE) as tmp:
        volumes, expected = fixture(args.cpu, Path(tmp), args.fetch, args.accel)
        result = subprocess.check_output([ROOT / ".build/test-ZFS", *volumes])
        print(result.decode(), end="")
        actual = [line for line in result.splitlines() if line.startswith(b"ALLOCATION ")]
        if len(expected) != 4 or expected != actual:
            raise RuntimeError(f"FreeBSD allocation mismatch: {expected!r} vs {actual!r}")


if __name__ == "__main__":
    main()
