#!/usr/bin/env python3
"""Exercise the Swift UFS2 reader on FreeBSD installer media and fresh newfs volumes."""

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

# vtbd0 is the snapshotted memstick. vtbd1 is the read-only test archive.
# Only the three temporary blank images are attached as writable devices.
SCRIPT = b"""set -eu
volume() {
    newfs -O 2 -b "$2" -f "$(($2 / 8))" "/dev/$1"
    mount "/dev/$1" /mnt
    mkdir /mnt/dir
    cp /tmp/sample /mnt/dir/data
    ln /mnt/dir/data /mnt/hard
    ln -s dir/data /mnt/link
    ln -s /dir /mnt/abs
    dd if=/tmp/sample of=/mnt/sparse bs=4096 count=1 seek=1024
    umount /mnt
}
volume vtbd2 4096
volume vtbd3 32768
volume vtbd4 65536
echo REFERENCE-DONE
"""


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("cpu", choices=REFERENCE["RELEASE"])
    parser.add_argument("--fetch", action="store_true")
    parser.add_argument("--accel", choices=("auto", "tcg", "hvf"), default="auto")
    args = parser.parse_args()
    emulator = "qemu-system-aarch64" if args.cpu == "arm64" else "qemu-system-x86_64"
    qemu = shutil.which(emulator)
    if not qemu:
        parser.error(f"Install {emulator} to generate the FreeBSD fixtures")
    firmware = Path(os.environ.get("QEMU_FIRMWARE", Path(qemu).resolve().parents[1] / "share/qemu"))
    CACHE.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=CACHE) as tmp:
        work = Path(tmp)
        media = REFERENCE["media"](args.cpu, args.fetch, work)
        archive = work / "payload.tar"
        sample = bytes(range(251)) * 10001  # reaches double indirection with 4 KiB blocks
        with tarfile.open(archive, "w") as tar:
            for name, data in (("run.sh", SCRIPT), ("sample", sample)):
                entry = tarfile.TarInfo(name)
                entry.size = len(data)
                tar.addfile(entry, io.BytesIO(data))
        argv = REFERENCE["command"](args.cpu, qemu, firmware, media, archive, args.accel)
        volumes = [work / f"ufs-{size}.img" for size in (4096, 32768, 65536)]
        for volume in volumes:
            with volume.open("xb") as out:
                out.truncate(64 << 20)
            argv.extend(["-drive", f"file={volume},if=virtio,format=raw"])
        REFERENCE["run"](args.cpu, argv, CACHE / f"ufs-{args.cpu}.log")
        subprocess.run([ROOT / ".build/test-UFS2", media, "--newfs", *volumes], check=True)


if __name__ == "__main__":
    main()
