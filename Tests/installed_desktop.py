#!/usr/bin/env python3
"""Check Xfce persistence on an installed root, then mount it under stock FreeBSD."""
import argparse
import os
from pathlib import Path
import runpy
import secrets
import shutil
import subprocess
import sys
import tarfile
import tempfile

from installed_root import ROOT, SCRUB, UFS, ZFS, boot, installer
import desktop_boot


def populate(args, disk, work, runtime):
    """Exercise growth past the old desktop table on an independent UFS copy."""
    script = """set -eu
test -c /dev/vtbd2p2
mount /dev/vtbd2p2 /mnt
base=/mnt/data/home/overflow
test -d /mnt/data/home
mkdir "$base"
dirs=$(jot -w '%03d' 132 0)
names=$(jot -w '%03d' 1000 0)
for i in $dirs; do
    dir="$base/d$i"
    mkdir "$dir"
    for n in $names; do : > "$dir/f$n"; done
done
echo swiftbsd-132000 > "$base/d131/last"
umount /mnt
echo CREATED-132000
echo REFERENCE-DONE
"""
    payload = work / "files.tar"
    with tarfile.open(payload, "x") as archive:
        installer.add(archive, "run.sh", script.encode("ascii"))
    qemu, firmware, accel = runtime
    media = installer.reference.media(args.arch, args.fetch, work)
    cmd = installer.reference.command(args.arch, qemu, firmware, media, payload, accel, memory_mib=3072)
    cmd += ["-drive", f"file={disk},if=virtio,format=raw"]
    data = installer.reference.run(args.arch, cmd, work / "populate.log", timeout=900)
    if b"CREATED-132000" not in data.splitlines():
        raise RuntimeError("Failed to populate the private UFS desktop")
    print("PASS FreeBSD prepared 132,000 files under /data/home", flush=True)


def reference(args, disk, work, runtime, token, *, after_checkpoint=False):
    # Do not run the installed payload in the reference VM. Require the
    # home marker, database and program to be ordinary files on p2.
    script = "set -eu\ntest ! -c /dev/vtbd2p3\n"
    script += UFS if args.fs == "ufs" else ZFS
    script += f"""
test "$(cat /mnt/root/swiftbsd-{token}.txt)" = "{token}"
test "$(cat /mnt/data/home/.boot-check-{token})" = "{token}"
test -s /mnt/usr/local/bin/jq
test -x /mnt/usr/local/bin/jq
test ! -L /mnt/usr/local/bin/jq
test "$(head -c 4 /mnt/usr/local/bin/jq | hexdump -ve '1/1 "%02x"')" = 7f454c46
test -s /mnt/data/pkgdb/local.sqlite
test "$(head -c 15 /mnt/data/pkgdb/local.sqlite)" = 'SQLite format 3'
for f in /mnt/data/home/.boot-check-{token} /mnt/data/pkgdb/local.sqlite /mnt/usr/local/bin/jq; do
    test "$(stat -f %d "$f")" = "$(stat -f %d /mnt)"
    stat -f '%N %z %p' "$f"
done
"""
    if getattr(args, "many_files", False):
        script += f"""
base=/mnt/data/home/overflow
for i in $(jot -w '%03d' 132 0); do
    set -- "$base/d$i"/f*
    test "$#" = 1000
done
test "$(cat "$base/d131/last")" = swiftbsd-132000
test "$(cat "$base/d131/new")" = "{token}"
test "$base/d131/new" -ef "$base/d131/link"
echo VERIFIED-MANY-FILES
"""
    if args.sparse:
        script += f"""
f=/mnt/data/home/.sparse-{token}
test "$(stat -f %z "$f")" = 34359738369
test "$(stat -f %b "$f")" -gt 0
test "$(stat -f %b "$f")" -lt 4096
{'test "$(stat -f %b "$f")" = "$(cat "$f.blocks")"' if args.fs == "ufs" else ""}
test "$(tail -c 1 "$f")" = X
echo VERIFIED-SPARSE
"""
    if getattr(args, "writeback", False):
        script += f"""
f=/mnt/data/home/.rewrite-{token}
(dd if=/dev/zero bs=65536 count=32 status=none && printf XY) | cmp - "$f"
echo VERIFIED-WRITEBACK
"""
    if args.editors:
        script += """
test -x /mnt/usr/local/bin/nvim
test -x /mnt/usr/local/bin/vim
test "$(cat /mnt/data/nvim-keys)" = 'nvim keyboard test'
test "$(cat /mnt/data/vim-keys)" = 'vim keyboard test'
echo VERIFIED-EDITORS
"""
    if args.firefox:
        script += """
# An absolute symlink would otherwise resolve inside the reference VM.
test "$(readlink /mnt/usr/local/bin/firefox)" = /usr/local/lib/firefox/firefox
test -x /mnt/usr/local/lib/firefox/firefox
test "$(head -c 4 /mnt/usr/local/lib/firefox/libxul.so | hexdump -ve '1/1 "%02x"')" = 7f454c46
test -s /mnt/data/firefox.log
test /mnt/usr/local/bin/libdeflate-gzip -ef /mnt/usr/local/bin/libdeflate-gunzip
test "$(stat -f %d /mnt/usr/local/bin/libdeflate-gzip)" = "$(stat -f %d /mnt)"
echo VERIFIED-FIREFOX
"""
    if args.links:
        extra = " post" if after_checkpoint else ""
        script += f"""
d=/mnt/data/home/test-{token}
grep -q {token} /mnt/usr/local/share/swiftbsd/index.html
test -s /mnt/boot/swiftbsd-local/share/swiftbsd/index.html
! grep -q {token} /mnt/boot/swiftbsd-local/share/swiftbsd/index.html || exit 1
test "$(stat -f %i "$d/second")" = "$(stat -f %i "$d/value")"
test "$(stat -f %l "$d/value")" = 2
test "$(stat -f %Lp "$d/value")" = 640
test "$(readlink "$d/link")" = value
printf '%s\\n' {token} more{extra} | cmp - "$d/link"
test ! -e "$d/old"
test "$(cat "$d/moved")" = old
test "$(cat "$d/b")" = first
test "$(cat "$d/c")" = next
echo VERIFIED-LINKS
"""
    if args.checkpoint:
        # Replay retires the previous chain. Ask stock OpenZFS to
        # allocate another log head before exporting the boot dataset.
        if args.online:
            script += """test "$(stat -f '%z' /mnt/data/pkgdb/repos/FreeBSD-ports/db)" -gt 16777216
"""
        script += """
tmp="$(mktemp /mnt/root/.log.XXXXXX)"
echo checkpoint >"$tmp"
fsync "$tmp"
rm "$tmp"
"""
    script += "umount /mnt\n" if args.fs == "ufs" else SCRUB
    if args.checkpoint:
        script += """
zdb -e -bc zroot >/tmp/verify 2>&1 || { cat /tmp/verify; exit 1; }
grep -F 'No leaks (block sum matches space maps exactly)' /tmp/verify || { cat /tmp/verify; exit 1; }
"""
    script += "echo VERIFIED-NATIVE-DESKTOP\necho REFERENCE-DONE\n"
    payload = work / "verify.tar"
    with tarfile.open(payload, "x") as archive:
        installer.add(archive, "run.sh", script.encode("ascii"))
    qemu, firmware, accel = runtime
    media = installer.reference.media(args.arch, args.fetch, work)
    cmd = installer.reference.command(args.arch, qemu, firmware, media, payload, accel, memory_mib=3072)
    cmd += ["-drive", f"file={disk},if=virtio,format=raw"]
    suffix = "-post" if after_checkpoint else ""
    log = ROOT / ".build/installed-root" / f"desktop-{args.arch}-{args.fs}-{token}{suffix}.log"
    log.parent.mkdir(exist_ok=True, parents=True)
    print(f"Checking native files under FreeBSD, log in {log}", flush=True)
    data = installer.reference.run(args.arch, cmd, log, timeout=600)
    if b"VERIFIED-NATIVE-DESKTOP" not in data.splitlines():
        raise RuntimeError(f"Missing independent content check, see {log}")
    print(f"PASS FreeBSD {args.arch} {args.fs} home marker, SQLite database and executable on root")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--arch", choices=("arm64", "amd64"), required=True)
    parser.add_argument("--fs", choices=("ufs", "zfs"), required=True)
    parser.add_argument("--accel", choices=("hvf", "tcg"))
    parser.add_argument("--controller", choices=("virtio", "ahci", "nvme"), default="virtio",
                        help="SwiftBSD disk controller (AHCI and NVMe are amd64 only)")
    parser.add_argument("--online", action="store_true", help="use quarterly instead of the offline test packages")
    parser.add_argument("--fetch", action="store_true")
    parser.add_argument("--sparse", action="store_true",
                        help="exercise a 32 GiB hole on a smaller root filesystem")
    parser.add_argument("--many-files", action="store_true",
                        help="create 132,000 files in FreeBSD before booting the UFS desktop")
    parser.add_argument("--writeback", action="store_true",
                        help="rewrite 2 MiB, verify changed pages and bound the ZFS write volume")
    parser.add_argument("--editors", action="store_true",
                        help="install Vim and Neovim, type into both and verify their saved files")
    parser.add_argument("--firefox", action="store_true",
                        help="also install Firefox online, open it after reboot and check its disk files")
    parser.add_argument("--links", action="store_true", help="check replacement, hardlinks, symlinks and chmod")
    parser.add_argument("--checkpoint", action="store_true",
                        help="reboot after stock ZFS replay, append through a hardlink and verify a second replay")
    parser.add_argument("image", type=Path)
    args = parser.parse_args()
    if args.many_files and args.fs != "ufs":
        parser.error("--many-files requires --fs ufs")
    if args.checkpoint and (args.fs != "zfs" or not args.links):
        parser.error("--checkpoint requires --fs zfs --links")
    if (args.firefox or args.editors) and not args.online:
        parser.error("--firefox and --editors require --online")
    if args.arch != "amd64" and args.controller != "virtio":
        parser.error("AHCI and NVMe require --arch amd64")
    source = args.image.resolve(strict=True)
    fmt = boot.disk_format(source)
    runtime = boot.runtime(args.arch, firmware=os.getenv("QEMU_FIRMWARE"), accel=args.accel)
    qemu, firmware, accel = runtime
    smoke = runpy.run_path(str(ROOT / "Arch/uefi/smoke-packages.py"))["smoke"]
    token = secrets.token_hex(12)
    cache = installer.reference.CACHE
    cache.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=cache) as directory:
        work = Path(directory)
        disk = work / "installed.raw"
        if sys.platform == "darwin" and fmt == "raw":
            subprocess.run(["cp", "-c", source, disk], check=True)
        else:
            subprocess.run(["qemu-img", "convert", "-f", fmt, "-O", "raw", source, disk], check=True)
        if disk.samefile(source):
            raise ValueError("Expected independent disk copy")
        disk.chmod(0o600)
        profile = desktop_boot.options(args.arch, args.fs, qemu, firmware, disk, accel, "raw",
                                       controller=args.controller)
        if args.many_files:
            populate(args, disk, work, runtime)
        profile.check_many_files = args.many_files
        profile.test_online = args.online
        profile.inspect_disk = True
        profile.check_links = args.links
        profile.check_sparse = args.sparse
        profile.check_writeback = args.writeback
        profile.check_editors = args.editors
        smoke(profile, disk, token=token, firefox=args.firefox)
        smoke(profile, disk, token=token, reopen=True, firefox=args.firefox)
        reference(args, disk, work, runtime, token)
        if args.checkpoint:
            profile.post_checkpoint = True
            smoke(profile, disk, token=token, reopen=True, firefox=args.firefox)
            post = work / "post"
            post.mkdir()
            reference(args, disk, post, runtime, token, after_checkpoint=True)
            print("PASS committed ZFS hardlink append, two FreeBSD replays, scrubs and space maps")


if __name__ == "__main__":
    try:
        main()
    except (ValueError, OSError, RuntimeError, subprocess.SubprocessError) as error:
        sys.exit(str(error))
