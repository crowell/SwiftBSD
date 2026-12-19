#!/usr/bin/env python3
"""Exercise the Swift UFS2 reader and writer on FreeBSD installer media and fresh newfs volumes."""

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
    journal=
    if [ "$2" = 32768 ]; then journal=-j; fi
    newfs -O 2 $journal -b "$2" -f "$(($2 / 8))" "/dev/$1"
    mount "/dev/$1" /mnt
    mkdir /mnt/dir
    echo retained >/mnt/dir/retained
    ln /mnt/dir/retained /mnt/dir/extra
    cp /tmp/sample /mnt/dir/data
    dd if=/tmp/sample of=/mnt/dir/indirect bs="$2" count=14
    ln /mnt/dir/data /mnt/hard
    ln -s dir/data /mnt/link
    ln -s /dir /mnt/abs
    dd if=/tmp/sample of=/mnt/sparse bs=4096 count=1 seek=1024
    umount /mnt
    tunefs -L SwiftBSD_RW "/dev/$1"
}
volume vtbd2 4096
volume vtbd3 32768
volume vtbd4 65536
echo REFERENCE-DONE
"""


CHECK = b"""set -eu
for dev in vtbd2 vtbd3 vtbd4; do
    fsck_ufs -fn "/dev/$dev" > /tmp/check 2>&1 || { cat /tmp/check; exit 1; }
    cat /tmp/check
    # fsck -n sometimes exits successfully despite a declined repair.
    awk '
        /^\\*\\* / { if ($3 == "5") complete++; next }
        /^[0-9]+ files, [0-9]+ used, [0-9]+ free / { summary++; next }
        NF { unexpected++ }
        END { exit !(complete == 1 && summary == 1 && !unexpected) }
    ' /tmp/check
    mount -o ro "/dev/$dev" /mnt
    test "$(cat /mnt/dir/persist)" = 'written by SwiftBSD'
    test "$(stat -f '%u %g %Lp %m' /mnt/dir/persist)" = '41 42 640 1700000000'
    case "$dev" in vtbd2) b=4096;; vtbd3) b=32768;; vtbd4) b=65536;; esac
    test "$(stat -f '%z %b' /mnt/dir/indirect)" = "$((12*b+10)) $((14*b/512))"
    test "$(dd if=/mnt/dir/indirect bs=$b skip=12 2>/dev/null)" = persisted
    test -d /mnt/dir/m
    test -L /mnt/dir/l
    test "$(readlink /mnt/dir/l)" = "$(printf '%0200d' 0 | tr 0 /)dir/m"
    test ! -e /mnt/dir/n
    test ! -e /mnt/dir/o
    test -f /mnt/dir/item-63
    test -f /mnt/dir/item-549
    n=$((b / 8))
    triple=$(((12 + n + n*n) * b))
    test "$(stat -f '%z %b' /mnt/dir/triple)" = "$((triple+2)) $((7*b/512))"
    test "$(tail -c 3 /mnt/dir/triple)" = XYZ
    length=25165824
    if [ "$dev" = vtbd3 ]; then length=@NATIVE_BYTES@; fi
    test "$(stat -f '%z' /mnt/dir/multi)" = "$length"
    test "$(tail -c 3 /mnt/dir/multi)" = ZZZ
    test "$(dd if=/mnt/dir/multi bs=1 skip=16777215 count=3 2>/dev/null)" = ZZZ
    test "$(stat -f '%u %g %Lp %l' /mnt/dir/sub/nested)" = '51 52 751 3'
    times=$(stat -f '%.9Fa %.9Fm %.9Fc %.9FB' /mnt/dir/sub/hard)
    echo "Restored UFS2 timestamps $times"
    test "$times" = '1600000000.123456789 1650000000.987654321 1700000000.333222111 1650000000.987654321'
    test "$(cat /mnt/dir/old/inside)" = child
    test "$(stat -f %i /mnt/dir/old/..)" = "$(stat -f %i /mnt/dir)"
    test "$(stat -f %i /mnt/dir/sub/hard)" = "$(stat -f %i /mnt/dir/sub/nested)"
    test "$(readlink /mnt/dir/short)" = sub/hard
    test "$(readlink /mnt/dir/long)" = "$(printf '%0600d' 0 | tr 0 /)dir/sub/nested"
    test "$(cat /mnt/dir/short)" = child
    test "$(cat /mnt/dir/final)" = replacement
    test "$(cat /mnt/dir/sub/nested)" = child
    test "$(cat /mnt/dir/retained)" = retained
    test ! -e /mnt/dir/sub/gone
    test ! -e /mnt/dir/extra
    cmp /tmp/expected /mnt/dir/data
    cmp /tmp/expected /mnt/hard
    cmp /tmp/expected /mnt/link
    umount /mnt
done
for dev in vtbd5 vtbd6 vtbd7; do
    fsck_ufs -fn "/dev/$dev" > /tmp/check 2>&1 || { cat /tmp/check; exit 1; }
    awk '
        /^\\*\\* / { if ($3 == "5") complete++; next }
        /^[0-9]+ files, [0-9]+ used, [0-9]+ free / { summary++; next }
        NF { unexpected++ }
        END { exit !(complete == 1 && summary == 1 && !unexpected) }
    ' /tmp/check
    mount -o ro "/dev/$dev" /mnt
    cmp /tmp/pair-left /mnt/dir/paired-left
    cmp /tmp/pair-right /mnt/dir/paired-right
    umount /mnt
done
# The second data write failed after a durable dirty marker and the first
# payload. Recover this private snapshot with stock FreeBSD fsck.
fsck_ufs -fy /dev/vtbd8 > /tmp/recover 2>&1 || test "$?" -eq 4
cat /tmp/recover
fsck_ufs -fn /dev/vtbd8 > /tmp/check 2>&1 || { cat /tmp/check; exit 1; }
cat /tmp/check
mount -o ro /dev/vtbd8 /mnt
dd if=/dev/zero of=/tmp/zero bs=512 count=1 2>/dev/null
cmp /tmp/pair-left /mnt/dir/paired-left
cmp /tmp/zero /mnt/dir/paired-right
umount /mnt
echo PAIR-RECOVERY-OK
echo REFERENCE-DONE
"""


def bundle(path, script, filename, sample, extras=()):
    with tarfile.open(path, "x") as tar:
        for name, data in (("run.sh", script), (filename, sample), *extras):
            entry = tarfile.TarInfo(name)
            entry.size = len(data)
            tar.addfile(entry, io.BytesIO(data))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("cpu", choices=REFERENCE["RELEASE"])
    parser.add_argument("--fetch", action="store_true")
    parser.add_argument("--large", action="store_true",
                        help="write a dense 160 MiB file on the 32 KiB desktop UFS2 geometry")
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
        bundle(archive, SCRIPT, "sample", sample)
        argv = REFERENCE["command"](args.cpu, qemu, firmware, media, archive, args.accel)
        volumes = [work / f"ufs-{size}.img" for size in (4096, 32768, 65536)]
        for volume in volumes:
            with volume.open("xb") as out:
                out.truncate((256 if args.large and volume == volumes[1] else 64) << 20)
            argv.extend(["-drive", f"file={volume},if=virtio,format=raw"])
        REFERENCE["run"](args.cpu, argv, CACHE / f"ufs-{args.cpu}.log")
        test = ROOT / ".build/test-UFS2"
        subprocess.run([test, media, "--newfs", *volumes], check=True)
        for volume in volumes:
            subprocess.run([test, "--write-newfs", volume], check=True)
        marker = b"changed across an indirect block"
        offset = 524 * 4096 - 3
        expected = sample[:offset] + marker + sample[offset + len(marker):]
        verify = work / "check.tar"
        length = (160 if args.large else 24) << 20
        bundle(verify, CHECK.replace(b"@NATIVE_BYTES@", str(length).encode("ascii")), "expected", expected,
               extras=(("pair-left", bytes([0xa5]) * 512), ("pair-right", bytes([0x5a]) * 512)))
        argv = REFERENCE["command"](args.cpu, qemu, firmware, media, verify, args.accel)
        for volume in volumes:
            argv.extend(["-drive", f"file={volume}.swift,if=virtio,format=raw,snapshot=on"])
        for volume in volumes:
            argv.extend(["-drive", f"file={volume}.pair,if=virtio,format=raw,snapshot=on"])
        argv.extend(["-drive", f"file={volumes[1]}.pair.dirty,if=virtio,format=raw,snapshot=on"])
        REFERENCE["run"](args.cpu, argv, CACHE / f"ufs-check-{args.cpu}.log")
        print(f"FreeBSD {args.cpu} fsck_ufs and cold mount verified all three edited disks")


if __name__ == "__main__":
    main()
