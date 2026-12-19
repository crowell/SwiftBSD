#!/usr/bin/env python3
r"""Upgrade a powered-off SwiftBSD amd64 or ARM64 HVF console disk to a new file.

Start with a trusted raw, standalone qcow2 or UTM console from a supported installer.
Power off the VM completely before copying. Never use a suspended guest.
Build with make -f Arch/uefi/Makefile native-efi NATIVE_LOGIN=1, then run

  python3 -B Tools/distribution/upgrade_console.py --fs zfs disk.raw --output new.qcow2
  python3 -B Tools/distribution/upgrade_console.py --fs ufs --min-disk-gib 12 disk.raw --output larger.qcow2

For ARM64 on Apple silicon, keep the original BOOTAA64.EFI and build with
make -f Arch/uefi/Makefile native-arm64-efi NATIVE_LOGIN=1 ACCEL=hvf.
Use a standalone .raw or .qcow2 image and the two trusted NativeLogin loaders.

  python3 -B Tools/distribution/upgrade_console.py --arch arm64 --fs ufs disk.raw \
    --previous-app old/BOOTAA64.EFI --app .build/uefi/NativeLoginARM64-hvf/EFI/BOOT/BOOTAA64.EFI \
    --output new.qcow2

The 51b3d85, b891927, 1b0c174, d79541c, c05cfe6 and e5a79dc amd64 console loaders are recognized automatically.
Keep any other EFI binary to supply as --previous-app on the next run.
The offline verification boot requires the original console login settings.
Keep the original image for rollback. This tool does not edit a VM bundle.
"""
import argparse
import hashlib
import os
from pathlib import Path
import platform
import subprocess
import sys
import tarfile
import tempfile

if __package__:
    from . import boot_installed as images, bsdinstall as installer, utm
else:
    import boot_installed as images
    import bsdinstall as installer
    import utm


BUILD = Path(__file__).resolve().parents[2] / ".build"
APP = BUILD / "uefi/NativeLogin/EFI/BOOT/BOOTX64.EFI"
MANIFEST = BUILD / "x86_64/native-login.bin"
ARM_MANIFEST = BUILD / "native-login.bin"
ARM_RELEASE_MANIFEST = "7096f9549a45346325d41be465ad9fa94bb762a273ec5566ae1e21355308bc9e"
# amd64 FreeBSD 15.2 console installers built at 51b3d85, b891927, 1b0c174, d79541c, c05cfe6 and e5a79dc.
RELEASE_LOADERS = (
    "4b2612eb8bb27b6cd31d8fde7e4b320f902f30110d09c4777e411678e2047ff6",
    "1a7c7c251a0a97e625d803680f3d1dc1536a8f4ebe9999dbb9f18afb55693d16",
    "9650ff5f93294a0c15d8cf7277747afcdae4a4ca2f0a26ab6fe26b0cccdd4850",
    "8b1bb92e6a5e3135d0baff30188cf4e6bb1f9ea3f78a4b30cf71f97c2f1bd529",
    "8950796bf79fa0324163292877301112d655aeb691a595af7aa2c1ccf650e8cc",
    "617022331b4fd35a1d4ae17a2e9ccc70aa54d33a98655ac412b0b9f8cea822bf",
)
RELEASE_MANIFEST = "926a1e1ff9a676671156c74e56ef8b4e70a32dc36dde3a956c17d4efdc2933c2"


def digest(data):
    return hashlib.sha256(data).hexdigest()


def kernel(path, manifest, arch="amd64"):
    data = installer.application(images.source(path), arch)
    expected = ARM_RELEASE_MANIFEST if arch == "arm64" else RELEASE_MANIFEST
    if digest(manifest) != expected or data.count(manifest) != 1:
        raise ValueError(f"Expected the installed {arch} console release's exact native login manifest")
    return data


UFS_CHECK = r"""
fsck_ufs -fn /dev/vtbd2p2 >/tmp/check 2>&1 || { cat /tmp/check; exit 1; }
cat /tmp/check
# fsck -n can return success after declining a repair.
awk '
    /^\*\* / { if ($3 == "5") complete++; next }
    /^[0-9]+ files, [0-9]+ used, [0-9]+ free / { summary++; next }
    NF { unexpected++ }
    END { exit !(complete == 1 && summary == 1 && !unexpected) }
' /tmp/check
"""
ZFS_MOUNT = """
kldload -n zfs
zpool import -N -R /mnt zroot
test "$(zpool get -H -o value bootfs zroot)" = zroot/ROOT/default
zfs mount zroot/ROOT/default
"""
ZFS_FINISH = """
zpool scrub -w zroot
zpool status zroot >/tmp/status
cat /tmp/status
grep -q 'state: ONLINE' /tmp/status
grep -q 'scan: scrub repaired 0B .* with 0 errors' /tmp/status
grep -q 'errors: No known data errors' /tmp/status
# Allocate a blank ZIL head for the Swift writer after stock replay.
probe="$(mktemp /mnt/.swiftbsd-log.XXXXXX)"
echo renew > "$probe"
fsync "$probe"
rm "$probe"
zpool export zroot
zdb -e -bc zroot
"""


# Run on an expanded private raw copy, after checking the previous loader
# and unmounting the filesystem. Refuse disks containing other partitions.
UFS_GROW = r"""
gpart backup vtbd2 > /tmp/gpt
awk '
    NR == 1 && $1 == "GPT" { gpt++; next }
    $1 == 1 && $2 == "efi" { efi++; next }
    $1 == 2 && $2 == "freebsd-ufs" { ufs++; next }
    END { exit !(NR == 3 && gpt == 1 && efi == 1 && ufs == 1) }
' /tmp/gpt
before="$(diskinfo /dev/vtbd2p2 | awk '{print $3}')"
gpart recover vtbd2
gpart resize -i 2 vtbd2
test "$(diskinfo /dev/vtbd2p2 | awk '{print $3}')" -gt "$before"
growfs -y /dev/vtbd2p2
"""


def expand_copy(disk, fs, minimum):
    if minimum is None:
        return False
    if fs != "ufs" or not 4 <= minimum <= 64:
        raise ValueError("--min-disk-gib requires UFS and a size from 4 to 64 GiB")
    target = minimum << 30
    if disk.stat().st_size >= target:
        return False
    with disk.open("r+b") as file:
        file.truncate(target)
    return True


def payload(path, fs, size, previous, app, *, grow=False):
    mount = ZFS_MOUNT if fs == "zfs" else UFS_CHECK + "mount -o nosuid,noexec /dev/vtbd2p2 /mnt"
    finish = ZFS_FINISH if fs == "zfs" else "umount /mnt\n" + UFS_CHECK
    if grow:
        if fs != "ufs":
            raise ValueError("Only UFS console copies support expansion")
        finish += UFS_GROW + UFS_CHECK
    script = f"""set -eu
test "$(diskinfo /dev/vtbd2 | awk '{{print $3}}')" = "{size}"
{mount}
test -d /mnt/boot
test ! -L /mnt/boot
cd /mnt/boot
test -f loader.efi
test ! -L loader.efi
case "$(sha256 -q loader.efi)" in
    {digest(app)}) echo "The requested kernel is already installed"; exit 1 ;;
    {"|".join(previous)}) ;;
    *) echo "Unexpected existing loader. Supply its exact --previous-app."; exit 1 ;;
esac
test -f loader.freebsd.efi
test ! loader.efi -ef loader.freebsd.efi
tmp="$(mktemp .loader.XXXXXX)"
cp /tmp/new.efi "$tmp"
chmod 644 "$tmp"
test "$(sha256 -q "$tmp")" = "{digest(app)}"
fsync "$tmp"
mv -f "$tmp" loader.efi
cmp /tmp/new.efi loader.efi
cd /mnt
{installer.CONSOLE_PKG}
{installer.x11_defaults()}
cd /
sync
{finish}
echo SWIFTBSD-UPGRADE-OK
echo REFERENCE-DONE
"""
    with tarfile.open(path, "x") as archive:
        installer.add(archive, "run.sh", script.encode("ascii"))
        installer.add(archive, "new.efi", app)


def replace(args, disk, work, previous, app):
    ref = installer.reference
    cpu = args.helper_arch
    qemu, firmware, accel = images.runtime(cpu, firmware=os.getenv("QEMU_FIRMWARE"), accel=args.accel)
    ref.CACHE.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=ref.CACHE) as tmp:
        media = ref.media(cpu, args.fetch, Path(tmp))
    bundle, log = work / "payload.tar", work / "helper.log"
    grow = expand_copy(disk, args.fs, getattr(args, "min_disk_gib", None))
    payload(bundle, args.fs, disk.stat().st_size, previous, app, grow=grow)
    cmd = ref.command(cpu, qemu, firmware, media, bundle, accel, memory_mib=3072)
    cmd += ["-drive", f"file={disk},format=raw,if=virtio"]
    print(f"Checking and updating a private copy with FreeBSD 15.2 {cpu} ({accel})", flush=True)
    try:
        output = ref.run(cpu, cmd, log, volume_mib=128, timeout=600)
        if b"SWIFTBSD-UPGRADE-OK" not in output.splitlines():
            raise RuntimeError("FreeBSD did not confirm the replacement")
        if args.fs == "zfs" and b"No leaks (block sum matches space maps exactly)" not in output:
            raise RuntimeError("ZFS space map verification failed")
    except RuntimeError as error:
        if log.is_file():
            print(log.read_bytes()[-1024:].decode("utf-8", "replace"), file=sys.stderr)
        raise RuntimeError("FreeBSD could not verify the upgrade. No image was published.") from error


def upgrade(args):
    arch = getattr(args, "arch", "amd64")
    if arch not in ("amd64", "arm64"):
        raise ValueError("Expected amd64 or arm64")
    source = args.image.expanduser()
    if arch == "arm64":
        if source.suffix.lower() == ".utm":
            raise ValueError("For ARM64 use a powered-off standalone .raw or .qcow2 disk")
        if not args.previous_app or not args.app:
            raise ValueError("ARM64 requires both --previous-app and --app from trusted HVF console builds")
    if source.suffix.lower() == ".utm":
        # Read only the managed disk name. Keep the same idle, standalone,
        # copy and integrity checks as for a directly selected disk.
        source = utm.bundle_disk(source)
    src = images.source(source)
    src_fmt, dst_fmt = images.image_format(src), images.image_format(args.output)
    folder = args.output.expanduser().parent.resolve()
    if any(p.suffix.lower() == ".utm" for p in (folder, *folder.parents)):
        raise ValueError("Choose an output outside any VM bundle")
    dest = installer.destination(args.output)
    default_manifest = ARM_MANIFEST if arch == "arm64" else MANIFEST
    manifest = images.source(args.manifest or default_manifest).read_bytes()
    app = kernel(args.app or APP, manifest, arch)
    previous = (digest(kernel(args.previous_app, manifest, arch)),) if args.previous_app else RELEASE_LOADERS
    if previous == (digest(app),):
        raise ValueError("The requested kernel is identical to the prior one")
    # The helper can use either architecture. Verify the resulting image on
    # the intended guest architecture and interrupt controller before release.
    qemu, firmware, accel = images.runtime(arch, firmware=os.getenv("QEMU_FIRMWARE"))
    if arch == "arm64" and accel != "hvf":
        raise ValueError("ARM64 console verification requires HVF on Apple silicon")
    with tempfile.TemporaryDirectory(dir=dest.parent, prefix=".console-upgrade-") as temp:
        work = Path(temp)
        private = work / ("source." + src_fmt)
        original = images.stage(src, private, guard=utm.require_idle)
        images.standalone(private, src_fmt)
        disk = private
        if src_fmt == "qcow2":
            disk = work / "disk.raw"
            subprocess.run(["qemu-img", "check", "-q", "-f", "qcow2", private], check=True)
            subprocess.run(["qemu-img", "convert", "-f", "qcow2", "-O", "raw", private, disk], check=True)
            images.standalone(disk, "raw")
        replace(args, disk, work, previous, app)
        ready = disk
        if dst_fmt == "qcow2":
            ready = work / "new.qcow2"
            subprocess.run(["qemu-img", "convert", "-f", "raw", "-O", "qcow2", disk, ready], check=True)
            images.standalone(ready, "qcow2")
            subprocess.run(["qemu-img", "check", "-q", "-f", "qcow2", ready], check=True)
            subprocess.run(["qemu-img", "compare", "-q", "-f", "raw", "-F", "qcow2", disk, ready], check=True)
        print(f"Checking {arch} EFI handoff, writable root, login and shutdown in a snapshot", flush=True)
        installer.boot(arch, args.fs, qemu, firmware, ready, accel, login=True)
        if images.fingerprint(src.lstat()) != original:
            raise ValueError("The input changed during the upgrade. Shut down the VM and retry.")
        ready.chmod(0o600)
        with ready.open("rb") as file:
            os.fsync(file.fileno())
        os.link(ready, dest)  # atomic publication only if still absent
    print(f"Verified {dest} with loader SHA-256 {digest(app)}")


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("image", type=Path, help="powered-off .utm, .qcow2 or .raw source")
    parser.add_argument("--arch", choices=("amd64", "arm64"), default="amd64",
                        help="target console (default amd64, ARM64 requires HVF and a standalone disk)")
    parser.add_argument("--output", type=Path, required=True, help="new .raw or .qcow2 image")
    parser.add_argument("--fs", required=True, choices=("ufs", "zfs"))
    parser.add_argument("--min-disk-gib", type=int,
                        help="expand a smaller two-partition UFS copy to this size (4–64 GiB)")
    parser.add_argument("--app", type=Path, help="new trusted NativeLogin EFI, required on ARM64")
    parser.add_argument("--previous-app", type=Path, help="prior trusted EFI, required on ARM64")
    parser.add_argument("--manifest", type=Path, help="target architecture's native-login.bin")
    parser.add_argument("--helper-arch", choices=("arm64", "amd64"),
                        default="arm64" if platform.machine() in ("arm64", "aarch64") else "amd64")
    parser.add_argument("--accel", choices=("auto", "tcg", "hvf"), default="auto", help="FreeBSD helper only")
    parser.add_argument("--fetch", action="store_true", help="download missing pinned FreeBSD helper media")
    upgrade(parser.parse_args())


if __name__ == "__main__":
    try:
        main()
    except (ValueError, OSError, RuntimeError, subprocess.SubprocessError) as error:
        sys.exit(str(error))
