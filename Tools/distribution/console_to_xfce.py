#!/usr/bin/env python3
"""Prepare an Xfce copy of a powered-off amd64 SwiftBSD UFS console.

The only VM this tool boots is a stock, offline FreeBSD helper. It writes
to a private copy. The input console, desktop seed and UTM settings stay
unchanged. Select the resulting disk separately with utm_desktop.py.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import platform
import subprocess
import sys
import tarfile
import tempfile

if __package__:
    from . import upgrade_console as console
else:
    import upgrade_console as console

images = console.images
installer = console.installer
# Two installed console releases and the service account update, plus the factory amd64
# native UFS desktop from bdd3514. The seed supplies a matching EFI manifest,
# boot files and session configuration. Never copy another user's home.
CONSOLES = (
    "9650ff5f93294a0c15d8cf7277747afcdae4a4ca2f0a26ab6fe26b0cccdd4850",
    "8b1bb92e6a5e3135d0baff30188cf4e6bb1f9ea3f78a4b30cf71f97c2f1bd529",
    "4b2612eb8bb27b6cd31d8fde7e4b320f902f30110d09c4777e411678e2047ff6",
)
SEED = "91c75a7c14c00885568bf2056b2b9fca367c9109a7b4c7e24c9ec94016673152"


def sha256(path):
    digest = hashlib.sha256()
    with path.open("rb") as source:
        for data in iter(lambda: source.read(1 << 20), b""):
            digest.update(data)
    return digest.hexdigest()


def script(size):
    return f"""set -eu
test "$(diskinfo /dev/vtbd2 | awk '{{print $3}}')" = "{size}"
if [ "$(fstyp -l /dev/vtbd2p2)" != "ufs SwiftBSD_RW" ]; then
    echo "Expected a writable SwiftBSD UFS root labelled SwiftBSD_RW"
    exit 1
fi
{console.UFS_CHECK}
mkdir /tmp/seed
mount -o ro,nosuid,noexec /dev/vtbd3p2 /tmp/seed
mount -o nosuid,noexec /dev/vtbd2p2 /mnt
cd /mnt
for dir in boot etc root var var/db usr usr/local; do
    test -d "$dir" && test ! -L "$dir" || exit 1
done
test -f boot/loader.efi
test ! -L boot/loader.efi
case "$(sha256 -q boot/loader.efi)" in
    {"|".join(CONSOLES)}) ;;
    *) echo "Expected a supported amd64 UFS console loader"; exit 1 ;;
esac
test -f boot/loader.freebsd.efi
test ! -L boot/loader.freebsd.efi
test -f etc/hostname
test ! -L etc/hostname
test ! boot/loader.freebsd.efi -ef boot/loader.efi
test "$(cat etc/hostname)" = swiftbsd-native
# Refuse any collisions, including broken symlinks. Keep the original boot
# block and all console user files, package records and local programs.
for name in boot/swiftbsd-local packages data etc/rc.local etc/rc.conf.local etc/machine-id; do
    if [ -e "$name" ] || [ -L "$name" ]; then
        echo "Existing desktop path $name, stopping"
        exit 1
    fi
done
for name in boot/swiftbsd-local packages etc/rc.local etc/rc.conf.local etc/machine-id; do
    cp -Rp "/tmp/seed/$name" "$name"
done
install -d -m 700 data data/home data/.swiftbsd data/pkgdb data/cache
# The native desktop resolves the same account names from /data/.swiftbsd.
# Move only validated account files on the private copy. A symlink, extra
# file or unsafe mode aborts the entire conversion before publication.
accounts=etc/.swiftbsd-pw
test ! -L "$accounts"
if [ -e "$accounts" ]; then
    test -d "$accounts"
    test "$(stat -f '%u:%g:%p' "$accounts")" = 0:0:40700
    for name in group passwd pwd.db master.passwd spwd.db; do
        file="$accounts/$name"
        test ! -L "$file"
        if [ -e "$file" ]; then
            test -f "$file"
            test "$(stat -f '%u:%g:%l' "$file")" = 0:0:1
            case "$name:$(stat -f '%p' "$file")" in
                *:100600|group:100644|passwd:100644|pwd.db:100644) ;;
                *) echo "Unexpected permissions on $name"; exit 1 ;;
            esac
            mv "$file" data/.swiftbsd/
        fi
    done
    rmdir "$accounts"
fi
test ! -L var/db/pkg
if test -d var/db/pkg; then
    for file in var/db/pkg/local.sqlite var/db/pkg/local.sqlite-wal var/db/pkg/local.sqlite-journal; do
        test ! -L "$file"
        if test -f "$file"; then
            cp -p "$file" data/pkgdb/
            cmp "$file" "data/pkgdb/$(basename "$file")"
        fi
    done
fi
for file in boot/swiftbsd-local/libexec/Xorg boot/swiftbsd-local/bin/xfce4-session \
    boot/swiftbsd-local/bin/xfce4-terminal boot/swiftbsd-local/etc/swiftbsd-session.sh \
    packages/pkg-static packages/online.conf etc/rc.local; do
    test -s "$file"
    cmp "/tmp/seed/$file" "$file"
done
new=$(mktemp boot/.xfce.XXXXXX)
cp /tmp/seed/boot/loader.efi "$new"
chmod 644 "$new"
fsync "$new"
mv "$new" boot/loader.efi
cmp /tmp/seed/boot/loader.efi boot/loader.efi
cd /
sync
umount /mnt
umount /tmp/seed
{console.UFS_CHECK}
echo SWIFTBSD-XFCE-COPY-OK
echo REFERENCE-DONE
"""


def install(args, work, disk, seed):
    ref = installer.reference
    cpu = args.helper_arch
    qemu, firmware, accel = images.runtime(cpu, firmware=os.getenv("QEMU_FIRMWARE"))
    ref.CACHE.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=ref.CACHE) as temp:
        media = ref.media(cpu, args.fetch, Path(temp))
    payload = work / "prepare.tar"
    with tarfile.open(payload, "x") as bundle:
        installer.add(bundle, "run.sh", script(disk.stat().st_size).encode("ascii"))
    command = ref.command(cpu, qemu, firmware, media, payload, accel, memory_mib=3072)
    command += ["-drive", f"file={disk},if=virtio,format=raw",
                "-drive", f"file={seed},if=virtio,format=qcow2,readonly=on"]
    log = work / "freebsd.log"
    try:
        result = ref.run(cpu, command, log, volume_mib=128, timeout=600)
        if b"SWIFTBSD-XFCE-COPY-OK" not in result.splitlines():
            raise RuntimeError("FreeBSD did not verify the desktop disk")
    except RuntimeError:
        if log.is_file():
            print(log.read_bytes()[-1250:].decode("utf-8", "replace"), file=sys.stderr)
        raise


def stage(path, dest):
    original = images.stage(path, dest, guard=console.utm.require_idle)
    fmt = images.image_format(path)
    images.standalone(dest, fmt)
    if fmt == "qcow2":
        info = json.loads(subprocess.check_output(["qemu-img", "info", "-f", "qcow2", "--output=json", dest]))
        if info.get("snapshots") or info.get("dirty-flag") or info.get("encrypted"):
            raise ValueError("Expected a cleanly powered-off disk without snapshots or encryption")
        subprocess.run(["qemu-img", "check", "-q", "-f", "qcow2", dest], check=True)
    return original


def prepare(args):
    source = args.image.expanduser()
    if source.suffix.lower() == ".utm":
        source = console.utm.bundle_disk(source)
    source = images.source(source)
    seed = images.source(args.seed)
    if images.image_format(seed) != "qcow2" or seed.samefile(source):
        raise ValueError("Choose a separate, original SwiftBSD amd64 UFS desktop seed")
    out = installer.destination(args.output)
    checksum = installer.destination(out.with_suffix(out.suffix + ".sha256"))
    if images.image_format(out) != "qcow2" or any(p.suffix.lower() == ".utm" for p in out.parents):
        raise ValueError("Choose an unused .qcow2 outside any VM bundle")
    with tempfile.TemporaryDirectory(dir=out.parent, prefix=".desktop-") as temp:
        work = Path(temp)
        factory = work / "factory.qcow2"
        print("Checking the desktop seed and copying the offline console", flush=True)
        seed_stat = stage(seed, factory)
        if sha256(factory) != SEED:
            raise ValueError("Expected the unmodified bdd3514 amd64 UFS desktop seed")
        fmt = images.image_format(source)
        staged = work / ("console." + fmt)
        source_stat = stage(source, staged)
        disk = staged
        if fmt == "qcow2":
            disk = work / "console.raw"
            subprocess.run(["qemu-img", "convert", "-f", "qcow2", "-O", "raw", staged, disk], check=True)
            images.standalone(disk, "raw")
        print("FreeBSD is checking UFS and adding desktop files to the private copy", flush=True)
        install(args, work, disk, factory)
        ready = work / "desktop.qcow2"
        subprocess.run(["qemu-img", "convert", "-f", "raw", "-O", "qcow2", disk, ready], check=True)
        images.standalone(ready, "qcow2")
        subprocess.run(["qemu-img", "check", "-q", "-f", "qcow2", ready], check=True)
        subprocess.run(["qemu-img", "compare", "-q", "-f", "raw", "-F", "qcow2", disk, ready], check=True)
        receipt = work / "digest"
        receipt.write_text(f"{sha256(ready)}  {out.name}\n", encoding="utf-8")
        for item in (receipt, ready):
            item.chmod(0o600)
            with item.open("rb") as stream:
                os.fsync(stream.fileno())
        for path, before in ((source, source_stat), (seed, seed_stat)):
            if images.fingerprint(path.lstat()) != before:
                raise ValueError("An input changed. Power off the VM before retrying.")
        os.link(receipt, checksum)
        try:
            os.link(ready, out)
        except OSError:
            if os.path.samestat(receipt.lstat(), checksum.lstat()):
                checksum.unlink()
            raise
    print(f"Prepared {out}. The original console and UTM settings are unchanged.")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("image", type=Path, help="stopped supported amd64 UFS console .utm, .raw or .qcow2")
    parser.add_argument("--seed", type=Path, required=True, help="original bdd3514 amd64 UFS .qcow2")
    parser.add_argument("--output", type=Path, required=True, help="new .qcow2 outside UTM")
    parser.add_argument("--fetch", action="store_true", help="fetch missing pinned FreeBSD helper media")
    parser.add_argument("--helper-arch", choices=["arm64", "amd64"],
                        default="arm64" if platform.machine() in ("arm64", "aarch64") else "amd64")
    prepare(parser.parse_args())


if __name__ == "__main__":
    try:
        main()
    except (ValueError, RuntimeError, OSError, subprocess.SubprocessError) as exc:
        sys.exit(str(exc))
