#!/usr/bin/env python3
"""Run FreeBSD 15.2 bsdinstall inside QEMU to create a new SwiftBSD raw disk."""
import argparse
import hashlib
import io
import os
from pathlib import Path
import runpy
import struct
import subprocess
import sys
import tarfile
import tempfile
from uuid import UUID

if __package__:
    from .boot_installed import boot_command, runtime
else:
    from boot_installed import boot_command, runtime

TOOLS = Path(__file__).resolve().parents[1]
ROOT = TOOLS.parent
sys.path.insert(0, str(TOOLS / "abi"))
import reference

ARCHIVES = runpy.run_path(str(TOOLS / "pack-world.py"))["ARCHIVES"]
MACHINE = {"amd64": 0x8664, "arm64": 0xaa64}
BOOT = {"amd64": "bootx64.efi", "arm64": "bootaa64.efi"}
SIZE = 4 << 30
PARTITION = {
    "efi": UUID("c12a7328-f81f-11d2-ba4b-00a0c93ec93b"),
    "ufs": UUID("516e7cb6-6ecf-11d6-8ff8-00022d09712b"),
    "zfs": UUID("516e7cba-6ecf-11d6-8ff8-00022d09712b"),
}
PLAN = {
    "ufs": 'PARTITIONS="vtbd2 GPT { auto freebsd-ufs / }"',
    "zfs": """export ZFSBOOT_DISKS=vtbd2
export ZFSBOOT_VDEV_TYPE=stripe
export ZFSBOOT_BOOT_TYPE=UEFI
export ZFSBOOT_PARTITION_SCHEME=GPT
export ZFSBOOT_POOL_CREATE_OPTIONS="-O compression=off -O atime=off"
export ZFSBOOT_SWAP_SIZE=0
export ZFSBOOT_CONFIRM_LAYOUT=""",
}


def application(path, arch):
    if not path.is_file() or not 512 <= path.stat().st_size <= 96 << 20:
        raise ValueError(f"Expected a regular EFI application file: {path}")
    data = path.read_bytes()
    # PE32+, COFF Machine, executable flag, optional header, EFI_APPLICATION.
    pe, = struct.unpack_from("<I", data, 60)
    if (data[:2] != b"MZ" or not 64 <= pe <= len(data) - 136 or
            data[pe:pe+4] != b"PE\0\0"):
        raise ValueError(f"Invalid PE header in {path}")
    machine, sections, optional, flags = struct.unpack_from("<HH12xHH", data, pe + 4)
    if (machine != MACHINE[arch] or not sections or not flags & 2 or optional < 112
            or pe + 24 + optional + sections * 40 > len(data)
            or struct.unpack_from("<H", data, pe + 24)[0] != 0x20b
            or struct.unpack_from("<H", data, pe + 24 + 68)[0] != 10):
        raise ValueError(f"Expected a {arch} EFI application: {path}")
    return data


def base_archive(arch, fetch):
    directory, _, machine, _, _ = reference.RELEASE[arch]
    digest = next(sha for sha, elf in ARCHIVES.items() if elf == machine)
    base = reference.BUILD / ("x86_64" if arch == "amd64" else "") / "base.txz"
    if not os.path.lexists(base):
        if not fetch:
            raise ValueError(f"Missing {base}. Pass --fetch for the pinned FreeBSD release.")
        base.parent.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(dir=base.parent) as work:
            download = Path(work) / base.name
            url = f"https://download.freebsd.org/releases/{directory}/15.2-RELEASE/base.txz"
            subprocess.run(["curl", "-fSL", "--proto", "=https", "--retry", "3", "-o", download, url],
                           check=True)
            reference.verify(download, digest)
            os.link(download, base)
    if not base.is_file():
        raise ValueError(f"Not a regular base archive: {base}")
    reference.verify(base, digest)
    return base, digest


# The optional reverse file index exceeds pkg's safe extraction budget
# in the console tmpfs. Keep normal signed catalogues and package checks.
# Run relative to the root of an offline installation. Preserve the user's
# configuration and refuse to walk symlinks into the installer.
CONSOLE_PKG = """for dir in usr usr/local usr/local/etc; do
    test ! -L "$dir"
    if [ ! -d "$dir" ]; then mkdir "$dir"; fi
done
conf=usr/local/etc/pkg.conf
if [ ! -e "$conf" ] && [ ! -L "$conf" ]; then
    echo 'PKG_RWHICH_DATABASE: no' > "$conf"
    chmod 644 "$conf"
    fsync "$conf"
fi"""


# Seed only the local login defaults. All X programs and drivers come
# from pkg. The same script runs in bsdinstall's chroot and offline in
# the FreeBSD helper. Never source an existing file in the guest root.
def x11_defaults():
    script = ["test -d root", "test ! -L root"]
    for leaf, mode in ((".xserverrc", "700"), (".xorg.conf", "644"), (".xinitrc", "700")):
        data = (TOOLS / "desktop/native" / leaf).read_text(encoding="ascii")
        if "SWIFTBSD_X11" in data or "END" in data.splitlines() or not data.endswith("\n"):
            raise ValueError(f"Invalid startx configuration file {leaf}")
        script.append(f"""if [ ! -e root/{leaf} ] && [ ! -L root/{leaf} ]; then
    cat > root/{leaf} <<'SWIFTBSD_X11'
{data}SWIFTBSD_X11
    chmod {mode} root/{leaf}
    fsync root/{leaf}
fi""")
    return "\n".join(script)


def plan(arch, fs, app_sha, target="vtbd2", *, desktop=False):
    """A bsdinstall script for our private VM or the media's placeholder."""
    if target not in ("vtbd2", "SWIFTBSD_TARGET"):
        raise ValueError("Unexpected installer target")
    console = "(cd / || exit 1\n" + CONSOLE_PKG + "\n" + x11_defaults() + "\n)" if not desktop else ""
    return f"""export nonInteractive=YES
DISTRIBUTIONS="base.txz swift.tar"
{PLAN[fs].replace('vtbd2', target)}

#!/bin/sh
set -e
test -s /boot/boot1.efi
# loader.efi can be a hard link to loader_lua.efi. Move the original
# name out of the way before installing the new executable.
mv /boot/loader.efi /boot/loader.freebsd.efi
cp /boot/SwiftBSD.efi /boot/loader.efi
test ! /boot/loader.efi -ef /boot/loader.freebsd.efi
test "$(sha256 -q /boot/loader.efi)" = "{app_sha}"
cp /boot/boot1.efi /boot/efi/efi/boot/{BOOT[arch]}
cp /boot/boot1.efi /boot/efi/efi/freebsd/loader.efi
cmp /boot/boot1.efi /boot/efi/efi/boot/{BOOT[arch]}
cmp /boot/boot1.efi /boot/efi/efi/freebsd/loader.efi
echo swiftbsd-native > /etc/hostname
dd if=/dev/zero of=/root/swiftbsd.txt bs=4096 count=1
chmod 600 /root/swiftbsd.txt
{'mkdir -p /usr/local' if desktop else console}
{'install -d -m 700 /data/home /data/.swiftbsd /data/pkgdb /data/cache' if desktop else ''}
fsync /root/swiftbsd.txt
echo
echo SWIFTBSD-PAYLOAD-OK
"""


def setup(arch, fs, base_sha, tar_sha, app_sha, *, desktop=False, size=SIZE):
    # No host paths or arbitrary shell commands enter either script. Require
    # the actual release MANIFEST to agree with the host pin before installing.
    return f"""set -e
export PATH=/bin:/sbin:/usr/bin:/usr/sbin TERM=xterm
export TMPDIR=/tmp BSDINSTALL_CHROOT=/mnt BSDINSTALL_DISTDIR=/tmp/dist
export BSDINSTALL_LOG=/tmp/installer.log
mount -t tmpfs tmpfs /var
mkdir -p /var/run /var/log /var/tmp /var/db
test -c /dev/vtbd2
test "$(diskinfo /dev/vtbd2 | awk '{{print $3}}')" = "{size}"
cd /tmp
cp /usr/freebsd-dist/MANIFEST dist/MANIFEST
test "$(awk '$1 == "base.txz" {{print $2}}' dist/MANIFEST)" = "{base_sha}"
test "$(sha256 -q dist/base.txz)" = "{base_sha}"
test "$(sha256 -q dist/swift.tar)" = "{tar_sha}"
printf 'swift.tar\\t%s\\t1\\tswift\\t"SwiftBSD EFI"\\ton\\n' "{tar_sha}" >> dist/MANIFEST
{"kldload -n zfs" if fs == "zfs" else ""}
cat >setup <<'END'
{plan(arch, fs, app_sha, desktop=desktop)}END
bsdinstall script /tmp/setup </dev/null || {{ tail -60 /tmp/installer.log; exit 1; }}
{"tunefs -L SwiftBSD_RW /dev/vtbd2p2" if fs == "ufs" else ""}
gpart show vtbd2
sync
echo SWIFTBSD-INSTALL-OK
echo REFERENCE-DONE
""".encode("ascii")


def add(archive, name, data):
    entry = tarfile.TarInfo(name)
    entry.size = len(data)
    archive.addfile(entry, io.BytesIO(data))


def package(app, desktop=None):
    stream = io.BytesIO()
    with tarfile.open(fileobj=stream, mode="w", format=tarfile.PAX_FORMAT if desktop else tarfile.USTAR_FORMAT) as swift:
        add(swift, "boot/SwiftBSD.efi", app)
        if desktop:
            if __package__:
                from .desktop_payload import add_desktop
            else:
                from desktop_payload import add_desktop
            add_desktop(swift, desktop)
    return stream.getvalue()


def payload(path, arch, fs, base, digest, app, *, desktop=False, size=SIZE):
    # vtbd1 is a read-only tar stream. Strip all host metadata including
    # archive paths, links and ownership before making it visible to FreeBSD.
    swift = package(app, arch if desktop else None)
    script = setup(arch, fs, digest, hashlib.sha256(swift).hexdigest(), hashlib.sha256(app).hexdigest(),
                   desktop=desktop, size=size)
    with tarfile.open(path, "w", format=tarfile.USTAR_FORMAT) as tar:
        with base.open("rb") as src:
            entry = tarfile.TarInfo("dist/base.txz")
            entry.size = os.fstat(src.fileno()).st_size
            tar.addfile(entry, src)
        add(tar, "dist/swift.tar", swift)
        add(tar, "run.sh", script)


def check_install(disk, fs, output, size=SIZE):
    lines = output.splitlines()
    if b"SWIFTBSD-PAYLOAD-OK" not in lines or b"SWIFTBSD-INSTALL-OK" not in lines:
        raise RuntimeError("FreeBSD did not confirm both EFI setup and bsdinstall completion")
    # Confirm the requested GPT types on the actual image after clean halt.
    with disk.open("rb") as src:
        if os.fstat(src.fileno()).st_size != size:
            raise RuntimeError("Unexpected installed image size")
        src.seek(512)
        header = src.read(512)
        lba, count, stride = struct.unpack_from("<QII", header, 72)
        if header[:8] != b"EFI PART" or not 2 <= lba <= 2048 or not 2 <= count <= 4096 or stride != 128:
            raise RuntimeError("Missing primary GPT")
        src.seek(lba * 512)
        table = src.read(count * stride)
        if len(table) != count * stride or any(table[2 * stride:]):
            raise RuntimeError("Expected only an ESP and the root partition")
        if table[:16] != PARTITION["efi"].bytes_le or table[128:144] != PARTITION[fs].bytes_le:
            raise RuntimeError(f"Expected EFI and freebsd-{fs} partitions")


def boot(arch, fs, qemu, firmware, disk, accel, login=False):
    cmd = boot_command(arch, qemu, firmware, disk, accel, writable=login)
    # Exercise post-EFI attachment before publishing login disks. A stale
    # ZIL head, damaged GPT or wrong root identity must fail the test.
    if login:
        cmd += ["-snapshot"]
    flag = "--native-rw-login-" if login else "--native-"
    subprocess.run([sys.executable, "-B", ROOT / "Tests/boot.py", flag + fs, *cmd], check=True)


def destination(path):
    # Never resolve through the last component. A dangling link counts as
    # existing, just like a regular file, directory, socket or device node.
    parent = path.expanduser().parent.resolve()
    dest = parent / path.name
    if os.path.lexists(dest):
        raise FileExistsError(f"Choose a new output file: {dest}")
    if Path("/dev") in dest.parents or "," in str(parent):
        raise ValueError(f"Invalid image directory: {parent}")
    parent.mkdir(parents=True, exist_ok=True)
    return dest


def install(args):
    dest = destination(args.output)
    arch, fs = args.arch, args.fs
    app = application(args.app, arch)
    qemu, firmware, accel = runtime(arch, args.qemu, args.firmware, args.accel)
    base, digest = base_archive(arch, args.fetch)
    reference.CACHE.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=reference.CACHE) as cache:
        media = reference.media(arch, args.fetch, Path(cache))
        if not media.is_file():
            raise ValueError(f"Expected regular FreeBSD media: {media}")
    # Give QEMU a private, newly created file, never the requested pathname.
    # Publish by hard link on the same filesystem only after every check.
    with tempfile.TemporaryDirectory(dir=dest.parent, prefix=".bsdinstall-") as temp:
        work = Path(temp)
        bundle, disk, log = work / "payload.tar", work / "disk.raw", work / "install.log"
        desktop = getattr(args, "desktop", False)
        gib = getattr(args, "disk_gib", None)
        size = ((20 if desktop else 4) if gib is None else gib) << 30
        if size < SIZE or size >= 1 << 57:
            raise ValueError("Expected a disk of at least 4 GiB within the kernel's LBA range")
        payload(bundle, arch, fs, base, digest, app, desktop=desktop, size=size)
        with disk.open("xb") as target:
            target.truncate(size)
        cmd = reference.command(arch, qemu, firmware, media, bundle, accel, memory_mib=3584)
        cmd += ["-drive", f"file={disk},format=raw,if=virtio"]
        print(f"Installing FreeBSD 15.2 and SwiftBSD on a new {arch} {fs.upper()} disk", flush=True)
        try:
            output = reference.run(arch, cmd, log, volume_mib=768 if desktop else 512, timeout=900)
            check_install(disk, fs, output, size)
        except (RuntimeError, subprocess.SubprocessError):
            if log.is_file():
                print(log.read_bytes()[-2048:].decode("utf-8", "replace"), file=sys.stderr)
            raise
        if args.test and desktop:
            if __package__:
                from .desktop_boot import verify
            else:
                from desktop_boot import verify
            verify(arch, fs, qemu, firmware, disk, accel)
        elif args.test:
            boot(arch, fs, qemu, firmware, disk, accel, args.login)
        os.link(disk, dest)
    print(dest)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--arch", required=True, choices=MACHINE)
    parser.add_argument("--fs", required=True, choices=PLAN)
    parser.add_argument("--app", required=True, type=Path, help="native-root SwiftBSD EFI application")
    parser.add_argument("--output", required=True, type=Path, help="new raw GPT image")
    parser.add_argument("--disk-gib", type=int, help="sparse disk size in GiB (default 4, or 20 for Xfce)")
    parser.add_argument("--fetch", action="store_true", help="download missing pinned FreeBSD releases")
    parser.add_argument("--test", action="store_true", help="verify the installed system before publication")
    parser.add_argument("--accel", choices=("hvf", "tcg"))
    parser.add_argument("--login", action="store_true", help="test the multi-user native login profile")
    parser.add_argument("--desktop", action="store_true", help="install Xfce with home and packages on the root filesystem")
    parser.add_argument("--qemu")
    parser.add_argument("--firmware", type=Path, default=os.getenv("QEMU_FIRMWARE"))
    install(parser.parse_args())


if __name__ == "__main__":
    try:
        main()
    except (ValueError, RuntimeError, OSError, subprocess.SubprocessError) as error:
        sys.exit(str(error))
