#!/usr/bin/env python3
"""Create an amd64 UEFI optical installer from an interactive.py USB image."""

import argparse
import os
from pathlib import Path
import platform
import re
import shutil
import struct
import subprocess
import sys
import tarfile
import tempfile

import bsdinstall as bsd
import interactive as usb

LABEL = "SWIFTBSD_SETUP"
CAPACITY = 1280 << 20


# Keep the same mount, destination, checksum, confirmation and recheck
# logic as the USB installer. Only the expected source changes. Reject
# other CD numbers as well as non-optical providers bearing this label.
def optical_script(script):
    changes = (
        (b'"/dev/ufs/SwiftBSD_Setup" && $3 == "ufs"', b'"/dev/iso9660/@LABEL@" && $3 == "cd9660"'),
        (b'"ufs/SwiftBSD_Setup"', b'"iso9660/@LABEL@"'),
        (b'$3 ~ /^(ada|da|nda|nvd|vtbd)[0-9]+s2a$/', b'$3 == "cd0"'),
        (b'                sub(/s2a$/, "", $3)\n', b''),
    )
    for original, replacement in changes:
        if script.count(original) != 1:
            raise ValueError("Unexpected USB installer source guard")
        script = script.replace(original, replacement)
    return script.replace(b"@LABEL@", LABEL.encode("ascii"))


# vtbd0 is the verified helper memstick snapshot. The script archive and
# source image (vtbd1 and vtbd2) are read-only. Write only to the guest's
# temporary filesystem and a new, initially blank, private file (vtbd3).
PREPARE = rb'''set -eu
test -c /dev/vtbd2s2a
test "$(diskinfo /dev/vtbd3 | awk '{print $3}')" = "@CAPACITY@"
mount -o ro /dev/vtbd2s2a /mnt
test "$(cat /mnt/etc/fstab)" = "/dev/ufs/SwiftBSD_Setup / ufs ro,noatime 1 1"
test ! -e /mnt/etc/installerconfig
grep -q 'clear; /usr/sbin/swiftbsd-install' /mnt/usr/libexec/bsdinstall/startbsdinstall
cd /tmp
dist=/mnt/usr/freebsd-dist
share=/mnt/usr/share/swiftbsd
test "$(sha256 -q "$dist/base.txz")" = "@BASE_SHA@"
swift=$(sha256 -q "$dist/swift.tar")
ufs=$(sha256 -q "$share/ufs")
zfs=$(sha256 -q "$share/zfs")
for kind in usb optical; do
    sed -e "s/@SWIFT_SHA@/$swift/g" -e "s/@UFS_SHA@/$ufs/g" -e "s/@ZFS_SHA@/$zfs/g" \
        "$kind.in" > "$kind"
done
cmp usb /mnt/usr/sbin/swiftbsd-install
sh -n optical
mkdir root
cp -a /mnt/. root
umount /mnt
echo '/dev/iso9660/@LABEL@ / cd9660 ro 0 0' > root/etc/fstab
install -m 755 optical root/usr/sbin/swiftbsd-install

# FreeBSD release/amd64/mkisoimages.sh uses a FAT El Torito image
# containing the release loader and a Rock Ridge filesystem.
mkdir -p esp/EFI/BOOT
cp root/boot/loader.efi esp/EFI/BOOT/BOOTX64.EFI
makefs -t msdos -o fat_type=12 -o sectors_per_cluster=1 -o volume_label=EFISYS \
    -s 2048k efi.img esp
makefs -D -t cd9660 -o 'bootimage=efi;efi.img' -o no-emul-boot \
    -o rockridge -o label=@LABEL@ setup.iso root
size=$(stat -f %z setup.iso)
test "$size" -le "@CAPACITY@"
dd if=setup.iso of=/dev/vtbd3 bs=1m
sync
echo "SWIFTBSD-ISO $size $(sha256 -q setup.iso)"
echo REFERENCE-DONE
'''


def bundle(path):
    base = next(digest for digest, machine in bsd.ARCHIVES.items() if machine == 62)
    script = usb.SCRIPT.read_bytes().replace(b"@BASE_SHA@", base.encode("ascii"))
    prepare = PREPARE.replace(b"@LABEL@", LABEL.encode("ascii"))
    prepare = prepare.replace(b"@BASE_SHA@", base.encode("ascii"))
    prepare = prepare.replace(b"@CAPACITY@", str(CAPACITY).encode("ascii"))
    with tarfile.open(path, "x", format=tarfile.USTAR_FORMAT) as tar:
        bsd.add(tar, "run.sh", prepare)
        bsd.add(tar, "usb.in", script)
        bsd.add(tar, "optical.in", optical_script(script))


def source_image(path, work, original):
    source = path.expanduser().resolve(strict=True)
    expected = original.stat().st_size + usb.EXTRA
    if Path("/dev") in source.parents or not source.is_file() or source.stat().st_size != expected:
        raise ValueError("Expected a regular interactive.py amd64 USB installer image")
    copy = work / "installer.img"
    with source.open("rb") as src, copy.open("xb") as dst:
        header = src.read(512)
        if (header[510:512] != b"\x55\xaa" or header[450] != 0xef or header[466] != 0xa5
                or struct.unpack_from("<II", header, 470) != (usb.SLICE, expected // 512 - usb.SLICE)):
            raise ValueError("Unexpected USB installer MBR")
        src.seek(usb.ROOT * 512 + 65536 + 680)
        if src.read(32) != usb.LABEL.ljust(32, b"\0"):
            raise ValueError("Missing SwiftBSD UFS installer label")
        src.seek(0)
        shutil.copyfileobj(src, dst, 1 << 20)
    return copy


def finish(iso, output):
    result = re.findall(rb"^SWIFTBSD-ISO ([0-9]+) ([0-9a-f]{64})$", output, re.MULTILINE)
    if len(result) != 1:
        raise RuntimeError("Missing ISO completion record from FreeBSD")
    length = int(result[0][0])
    if not 16 << 20 <= length <= CAPACITY or length % 2048:
        raise RuntimeError("Invalid optical image size")
    with iso.open("r+b") as f:
        f.truncate(length)
        f.seek(16 * 2048)
        pvd, boot = f.read(2048), f.read(2048)
        if (pvd[:7] != b"\x01CD001\x01" or pvd[40:72].rstrip(b" ") != LABEL.encode("ascii")
                or boot[:7] != b"\x00CD001\x01" or not boot[7:].startswith(b"EL TORITO SPECIFICATION")):
            raise RuntimeError("Missing ISO label or El Torito descriptor")
        f.seek(struct.unpack_from("<I", boot, 71)[0] * 2048)
        catalog = f.read(64)
        if (len(catalog) != 64 or catalog[:2] != b"\x01\xef"
                or catalog[30:34] != b"\x55\xaa\x88\0"
                or sum(struct.unpack_from("<16H", catalog)) % 65536):
            raise RuntimeError("Invalid EFI boot catalog")
    bsd.reference.verify(iso, result[0][1].decode("ascii"))


def build(args):
    dest = bsd.destination(args.output)
    cpu = args.helper
    qemu = shutil.which("qemu-system-aarch64" if cpu == "arm64" else "qemu-system-x86_64")
    if not qemu:
        raise ValueError(f"Install QEMU for the {cpu} helper guest")
    firmware = args.firmware or Path(qemu).resolve().parents[1] / "share/qemu"
    bsd.reference.CACHE.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=dest.parent, prefix=".installeriso-") as temp:
        work = Path(temp)
        original = bsd.reference.media("amd64", args.fetch, work)
        helper = original if cpu == "amd64" else bsd.reference.media(cpu, args.fetch, work)
        if not original.is_file() or not helper.is_file():
            raise ValueError("Expected regular FreeBSD release image files")
        installer = source_image(args.image, work, original)
        payload, iso, log = work / "payload.tar", work / "SwiftBSD.iso", work / "iso.log"
        bundle(payload)
        with iso.open("xb") as out:
            out.truncate(CAPACITY)
        argv = bsd.reference.command(cpu, qemu, firmware, helper, payload, args.accel, memory_mib=4096)
        argv.extend(["-drive", f"file={installer},format=raw,if=virtio,readonly=on",
                     "-drive", f"file={iso},format=raw,if=virtio"])
        print(f"Building an amd64 UEFI ISO in a disposable FreeBSD {cpu} VM", flush=True)
        try:
            output = bsd.reference.run(cpu, argv, log, volume_mib=2400, timeout=600)
            finish(iso, output)
        except (RuntimeError, ValueError, subprocess.SubprocessError):
            if log.is_file():
                print(log.read_bytes()[-2048:].decode("utf-8", "replace"), file=sys.stderr)
            raise
        if args.test:
            import interactive_vm
            interactive_vm.verify(iso, firmware, args.login, optical=True)
        os.link(iso, dest)
    print(dest)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--image", type=Path, required=True, help="trusted USB installer from interactive.py")
    parser.add_argument("--output", type=Path, required=True, help="new optical image file")
    parser.add_argument("--helper", choices=("arm64", "amd64"),
                        default="arm64" if platform.machine() in ("arm64", "aarch64") else "amd64")
    parser.add_argument("--accel", choices=("auto", "hvf", "tcg"), default="auto")
    parser.add_argument("--firmware", type=Path, default=os.getenv("QEMU_FIRMWARE"))
    parser.add_argument("--fetch", action="store_true", help="fetch missing pinned FreeBSD media")
    parser.add_argument("--test", action="store_true", help="check UFS and ZFS installs on temporary QEMU disks")
    parser.add_argument("--login", action="store_true",
                        help="test the login profile, including UTM-style PS/2 and USB consoles")
    args = parser.parse_args()
    if args.login and not args.test:
        parser.error("--login requires --test")
    build(args)


if __name__ == "__main__":
    try:
        main()
    except (OSError, RuntimeError, ValueError, subprocess.SubprocessError) as error:
        sys.exit(str(error))
