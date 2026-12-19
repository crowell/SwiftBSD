#!/usr/bin/env python3
"""Make a relocatable QEMU desktop folder from freshly installed raw disks."""
import argparse
from hashlib import sha256
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

if __package__:
    from .boot_installed import disk_format
else:
    from boot_installed import disk_format

ROOT = Path(__file__).resolve().parents[2]
RUNTIME = (
    "Tools/distribution/desktop_boot.py", "Tools/distribution/boot_installed.py",
    "Arch/uefi/smoke-packages.py", "Tools/desktop/smoke.py", "Tools/desktop/session.py",
    "Tools/desktop/stage.py", "Tools/desktop/repository.py", "Tools/pack-base.py", "Tests/Display.py",
    "Arch/uefi/BSDINSTALL.md", "Arch/uefi/INTEL.md", "Arch/uefi/README.md",
)
ZFS_TOOLS = (
    "Tools/distribution/native_bundle.py", "Tools/distribution/zfs_checkpoint.py",
    "Tools/distribution/ZFSCheckpointProbe.swift", "Tools/distribution/bsdinstall.py",
    "Tools/abi/reference.py", "Tools/pack-world.py", "Kernel/NativeGPT.swift",
    *(p.relative_to(ROOT).as_posix() for p in sorted((ROOT / "Kernel").glob("ZFS*.swift"))),
)
PROFILES = ("arm64-ufs", "arm64-zfs", "amd64-ufs", "amd64-zfs")


def digest(path):
    h = sha256()
    with path.open("rb") as stream:
        for part in iter(lambda: stream.read(1 << 20), b""):
            h.update(part)
    return h.hexdigest()


def convert(key, source, destination, *, compress=True):
    if disk_format(source) != "raw":
        raise ValueError(f"Expected a raw bsdinstall disk for {key}")
    disk = destination / f"SwiftBSD-{key}.qcow2"
    if disk.exists() or disk.is_symlink():
        raise ValueError(f"Destination already exists at {disk}")
    options = ["-c"] if compress else []
    subprocess.run(["qemu-img", "convert", "-f", "raw", "-O", "qcow2", *options, source, disk], check=True)
    subprocess.run(["qemu-img", "check", "-q", "-f", "qcow2", disk], check=True)
    subprocess.run(["qemu-img", "compare", "-q", "-f", "raw", "-F", "qcow2", source, disk], check=True)
    return disk


def launch(key, destination, disk):
    arch, fs = key.split("-")
    accel = "hvf" if arch == "arm64" else "tcg"
    launcher = destination / f"Start {arch} {fs.upper()}.command"
    with launcher.open("x", encoding="utf-8") as script:
        script.write(f"""#!/bin/sh
set -eu
cd "$(dirname "$0")"
export PATH="/opt/homebrew/bin:/opt/local/bin:/usr/local/bin:$PATH"
exec python3 -B Tools/distribution/desktop_boot.py --arch {arch} --accel {accel} {disk.name} "$@"
""")
    launcher.chmod(0o755)
    if fs == "zfs":
        renew = destination / f"Renew {arch} ZFS.command"
        with renew.open("x", encoding="utf-8") as script:
            script.write(f"""#!/bin/sh
set -eu
cd "$(dirname "$0")"
export PATH="/opt/homebrew/bin:/opt/local/bin:/usr/local/bin:$PATH"
echo 'Use only after shutting down this VM. The original image will be preserved.'
exec python3 -B Tools/distribution/native_bundle.py --renew-zfs --fetch --uncompressed \
    --{key} {disk.name} --output "../SwiftBSD-{key}-$(date +%Y%m%d-%H%M%S)" "$@"
""")
        renew.chmod(0o755)


def renew_desktop(profiles, destination, *, fetch, compress):
    """Replay one powered-off ZFS desktop and package a new independent copy."""
    if len(profiles) != 1 or next(iter(profiles)) not in ("amd64-zfs", "arm64-zfs"):
        raise ValueError("--renew-zfs requires exactly one ZFS desktop image")
    if __package__:
        from . import zfs_checkpoint
    else:
        import zfs_checkpoint
    dest = zfs_checkpoint.installer.destination(destination)
    key, image = next(iter(profiles.items()))
    with tempfile.TemporaryDirectory(dir=dest.parent, prefix=".desktop-renew-") as temp:
        disk = Path(temp) / "replayed.raw"
        args = argparse.Namespace(arch=key.split("-")[0], image=image, output=disk,
                                  accel="auto", fetch=fetch)
        zfs_checkpoint.checkpoint(args)
        build({key: disk}, dest, compress=compress)
    print(f"Open the Start launcher in {dest}. Your previous disk is unchanged.")


def build(profiles, destination, *, compress=True):
    if not profiles:
        raise ValueError("Select at least one installed desktop image")
    destination.mkdir(mode=0o700)
    zfs = any(key.endswith("-zfs") for key in profiles)
    for relative in RUNTIME + (ZFS_TOOLS if zfs else ()):
        target = destination / relative
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(ROOT / relative, target)
    for key, source in profiles.items():
        print(f"Converting and comparing {key}", flush=True)
        disk = convert(key, source.resolve(strict=True), destination, compress=compress)
        launch(key, destination, disk)
    (destination / "START HERE.txt").write_text("""SwiftBSD experimental Xfce desktop

Use Python 3 and QEMU with EDK2 firmware. On an Apple silicon Mac open
Start arm64 UFS.command to use hardware acceleration. The amd64 images
use emulation. Run one launcher per image. Keep a backup before use.

Each launcher opens a writable VM with outbound networking and no port
forwards. You are root in the guest. Try these in Xfce Terminal.

    mount
    echo hello > /root/my-file
    pkg install -y jq
    jq --version
    /sbin/reboot -pq

Open the same launcher again and run cat /root/my-file and jq --version.
New bsdinstall desktops keep /data/home, /data/pkgdb and installed
programs on the native root. Older disks with p3 keep their separate
volume. The boot files remain pinned. The experimental ZFS intent log
has a disk-dependent capacity and requires offline renewal.
For longer sessions use UFS. See Arch/uefi/BSDINSTALL.md
for the supported operations and recovery limits. Use disposable data.
To exercise SATA or NVMe with an amd64 desktop from the host terminal,
open this directory and run one of the following commands.

    ./"Start amd64 UFS.command" --controller ahci
    ./"Start amd64 ZFS.command" --controller nvme

These options select a QEMU controller. They never pass through a host
disk. See Arch/uefi/INTEL.md for the experimental PC installer.
Verify SHA256SUMS before first boot. The disk checksum changes with use.
""", encoding="utf-8")
    if zfs:
        with (destination / "START HERE.txt").open("a", encoding="utf-8") as out:
            out.write("""
ZFS maintenance

Before the log fills, run sync and /sbin/reboot -pq in Xfce Terminal
and wait for the VM to close. Open the matching Renew command once.
It uses the Swift compiler (tested with Swift 6.4) and downloads verified
FreeBSD installer media if needed. Allow space for multiple disk copies.
FreeBSD replays the log on a private copy, scrubs the pool and checks its
space maps. After success, use Start in the NEW timestamped folder beside
this one. Keep the previous folder as a backup. The two copies diverge.
""")
    files = [p for p in sorted(destination.rglob("*")) if p.is_file()]
    with (destination / "SHA256SUMS").open("x", encoding="utf-8") as out:
        for path in files:
            print(digest(path), path.relative_to(destination), sep="  ", file=out)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for key in PROFILES:
        parser.add_argument("--" + key, dest=key, type=Path)
    parser.add_argument("--uncompressed", action="store_true",
                        help="trade more host disk space for faster random reads during boot and pkg checks")
    parser.add_argument("--renew-zfs", action="store_true",
                        help="replay one powered-off ZFS desktop with FreeBSD before packaging")
    parser.add_argument("--fetch", action="store_true", help="download verified FreeBSD media for renewal")
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    sources = {key: vars(args)[key] for key in PROFILES if vars(args)[key] is not None}
    if args.renew_zfs:
        renew_desktop(sources, args.output, fetch=args.fetch, compress=not args.uncompressed)
        return
    if args.fetch:
        parser.error("--fetch requires --renew-zfs")
    build(sources, args.output, compress=not args.uncompressed)
    print(args.output)


if __name__ == "__main__":
    try:
        main()
    except (ValueError, OSError, RuntimeError, subprocess.SubprocessError) as exc:
        sys.exit(str(exc))
