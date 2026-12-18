#!/usr/bin/env python3
"""Build an offline amd64 SwiftBSD installer from verified FreeBSD 15.2 media."""

import argparse
import hashlib
import os
from pathlib import Path
import platform
import shutil
import struct
import subprocess
import sys
import tarfile
import tempfile

import bsdinstall as bsd

# The pinned amd64 mini-memstick consists of an ESP and a FreeBSD MBR
# slice with a BSD disklabel. Preserve all the release's boot code.
SLICE = 66585
OFFSET = 16
ROOT = SLICE + OFFSET
EXTRA = 512 << 20
LABEL = b"SwiftBSD_Setup"
SCRIPT = Path(__file__).with_name("swiftbsd-install.sh")

# FreeBSD's helper guest boots its own read-only installer snapshot. The
# writable vtbd2 is only the extracted UFS2 filesystem of the amd64 copy.
PREPARE = rb'''set -eu
test -c /dev/vtbd2
test "$(diskinfo /dev/vtbd2 | awk '{print $3}')" = "@SIZE@"
tunefs -A -L SwiftBSD_Setup /dev/vtbd2
growfs -y /dev/vtbd2
mount /dev/vtbd2 /mnt
test ! -e /mnt/etc/installerconfig
cd /mnt
echo '/dev/ufs/SwiftBSD_Setup / ufs ro,noatime 1 1' > etc/fstab
dist=usr/freebsd-dist
test "$(awk '$1 == "base.txz" {print $2}' "$dist/MANIFEST")" = "@BASE_SHA@"
cp /tmp/base.txz /tmp/swift.tar "$dist/"
test "$(sha256 -q "$dist/base.txz")" = "@BASE_SHA@"
test "$(sha256 -q "$dist/swift.tar")" = "@SWIFT_SHA@"
printf 'swift.tar\t%s\t1\tswift\t"SwiftBSD EFI"\ton\n' "@SWIFT_SHA@" >> "$dist/MANIFEST"
mkdir usr/share/swiftbsd
cp /tmp/ufs /tmp/zfs usr/share/swiftbsd/
cp /tmp/swiftbsd-install usr/sbin/
chmod 755 usr/sbin/swiftbsd-install
sh -n usr/sbin/swiftbsd-install

# Keep FreeBSD's menu, live environment, shell and shutdown handling.
# Replace just the Install branch, leaving /usr/sbin/bsdinstall intact.
menu=usr/libexec/bsdinstall/startbsdinstall
sed -i '' -e 's/--title "Welcome"/--title "SwiftBSD"/' \
    -e 's/Welcome to ${OSNAME}! Would you like to begin an installation or use the live system?/Install SwiftBSD with FreeBSD bsdinstall, open a shell, or use the live system?/' \
    -e 's|^[[:space:]]*bsdinstall$|    clear; /usr/sbin/swiftbsd-install|' \
    -e 's/Installation of ${OSNAME} complete!/Installation of SwiftBSD complete!/' "$menu"
grep -q 'clear; /usr/sbin/swiftbsd-install' "$menu"
grep -q 'Install SwiftBSD with FreeBSD' "$menu"
sh -n "$menu"
cd /
umount /mnt
echo SWIFTBSD-MEDIA-READY
echo REFERENCE-DONE
'''


def split(media, volume):
    """Extract a new private UFS2 disk and update the copied partition sizes."""
    with media.open("rb") as source:
        prefix = bytearray(source.read(ROOT * 512))
        total = os.fstat(source.fileno()).st_size
        if (total % 512 or len(prefix) != ROOT * 512 or prefix[510:512] != b"\x55\xaa"
                or prefix[450] != 0xef or prefix[466] != 0xa5
                or struct.unpack_from("<II", prefix, 470) != (SLICE, total // 512 - SLICE)):
            raise ValueError("Unexpected amd64 release MBR")
        label = (SLICE + 1) * 512
        if (struct.unpack_from("<I", prefix, label)[0] != 0x82564557
                or struct.unpack_from("<H", prefix, label + 138)[0] != 8
                or struct.unpack_from("<II", prefix, label + 148) != (total // 512 - ROOT, OFFSET)
                or prefix[label + 160] != 7):
            raise ValueError("Unexpected amd64 release BSD disklabel")
        with volume.open("x+b") as out:
            shutil.copyfileobj(source, out, 1 << 20)
            out.truncate(total - ROOT * 512 + EXTRA)
            # Both releases use the same label. Avoid booting the wrong
            # userland before tunefs can update all superblock copies.
            out.seek(65536)
            sb = out.read(8192)
            if (sb[680:696] != b"FreeBSD_Install\0" or sb[1308:1312] != bytes(4)
                    or struct.unpack_from("<I", sb, 1372)[0] != 0x19540119):
                raise ValueError("Unexpected installer superblock")
            out.seek(65536 + 680)
            out.write(LABEL.ljust(32, b"\0"))

    length = (total + EXTRA) // 512 - SLICE
    struct.pack_into("<I", prefix, 474, length)
    # The release disklabel has one sector per cylinder, raw partition c.
    for field in (52, 60, 180):
        struct.pack_into("<I", prefix, label + field, length)
    struct.pack_into("<I", prefix, label + 148, length - OFFSET)
    struct.pack_into("<H", prefix, label + 136, 0)
    checksum = 0
    for word in struct.unpack_from("<138H", prefix, label):
        checksum ^= word
    struct.pack_into("<H", prefix, label + 136, checksum)
    return prefix


def payload(path, app, base, digest, size):
    swift = bsd.package(app)
    plans = {fs: bsd.plan("amd64", fs, hashlib.sha256(app).hexdigest(),
                          target="SWIFTBSD_TARGET").encode("ascii") for fs in ("ufs", "zfs")}
    script, prepare = SCRIPT.read_bytes(), PREPARE
    values = {"SIZE": str(size), "BASE_SHA": digest, "SWIFT_SHA": hashlib.sha256(swift).hexdigest()}
    for fs, plan in plans.items():
        if plan.count(b"SWIFTBSD_TARGET") != 1:
            raise ValueError("Invalid interactive installation plan")
        values[fs.upper() + "_SHA"] = hashlib.sha256(plan).hexdigest()
    for key, value in values.items():
        token = f"@{key}@".encode("ascii")
        script = script.replace(token, value.encode("ascii"))
        prepare = prepare.replace(token, value.encode("ascii"))
    with tarfile.open(path, "x", format=tarfile.USTAR_FORMAT) as tar:
        with base.open("rb") as src:
            entry = tarfile.TarInfo("base.txz")
            entry.size = os.fstat(src.fileno()).st_size
            tar.addfile(entry, src)
        bsd.add(tar, "swift.tar", swift)
        bsd.add(tar, "swiftbsd-install", script)
        for fs, plan in plans.items():
            bsd.add(tar, fs, plan)
        bsd.add(tar, "run.sh", prepare)


def build(args):
    destination = bsd.destination(args.output)
    app = bsd.application(args.app, "amd64")
    cpu = args.helper
    qemu = shutil.which("qemu-system-aarch64" if cpu == "arm64" else "qemu-system-x86_64")
    if not qemu:
        raise ValueError(f"Install QEMU for the {cpu} helper guest")
    firmware = args.firmware or Path(qemu).resolve().parents[1] / "share/qemu"
    base, digest = bsd.base_archive("amd64", args.fetch)
    bsd.reference.CACHE.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=destination.parent, prefix=".interactive-") as folder:
        work = Path(folder)
        media = bsd.reference.media("amd64", args.fetch, work)
        helper = media if cpu == "amd64" else bsd.reference.media(cpu, args.fetch, work)
        if not media.is_file() or not helper.is_file():
            raise ValueError("Expected regular FreeBSD release image files")
        volume, bundle, log = work / "root.img", work / "payload.tar", work / "prepare.log"
        prefix = split(media, volume)
        size = volume.stat().st_size
        payload(bundle, app, base, digest, size)
        argv = bsd.reference.command(cpu, qemu, firmware, helper, bundle, args.accel, memory_mib=3072)
        argv.extend(["-drive", f"file={volume},format=raw,if=virtio"])
        print(f"Preparing amd64 installation media inside a FreeBSD {cpu} VM", flush=True)
        try:
            output = bsd.reference.run(cpu, argv, log, volume_mib=512, timeout=420)
            if b"SWIFTBSD-MEDIA-READY" not in output.splitlines() or volume.stat().st_size != size:
                raise RuntimeError("FreeBSD did not confirm a successful media build")
        except (RuntimeError, subprocess.SubprocessError):
            if log.is_file():
                print(log.read_bytes()[-3072:].decode("utf-8", "replace"), file=sys.stderr)
            raise
        result = work / "SwiftBSD.img"
        with result.open("xb") as out, volume.open("rb") as src:
            out.write(prefix)
            shutil.copyfileobj(src, out, 1 << 20)
        if args.test or args.test_pc:
            import interactive_vm
            if args.test:
                interactive_vm.verify(result, firmware, args.login)
            if args.test_pc:
                interactive_vm.verify(result, firmware, args.login, pc=True)
        os.link(result, destination)
    print(destination)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path, required=True, help="new image file")
    parser.add_argument("--app", type=Path, required=True, help="native-root amd64 SwiftBSD EFI application")
    parser.add_argument("--fetch", action="store_true", help="download missing pinned FreeBSD files")
    parser.add_argument("--helper", choices=("arm64", "amd64"),
                        default="arm64" if platform.machine() in ("arm64", "aarch64") else "amd64")
    parser.add_argument("--accel", choices=("auto", "hvf", "tcg"), default="auto")
    parser.add_argument("--firmware", type=Path, default=os.getenv("QEMU_FIRMWARE"))
    parser.add_argument("--test", action="store_true",
                        help="install both filesystems in disposable QEMU VMs and boot each result")
    parser.add_argument("--test-pc", action="store_true",
                        help="test xHCI USB installation to SATA UFS2 and NVMe ZFS in disposable QEMU VMs")
    parser.add_argument("--login", action="store_true", help="test a native login-profile EFI application")
    args = parser.parse_args()
    if args.login and not (args.test or args.test_pc):
        parser.error("--login requires --test or --test-pc")
    build(args)


if __name__ == "__main__":
    try:
        main()
    except (OSError, RuntimeError, ValueError, subprocess.SubprocessError) as error:
        sys.exit(str(error))
