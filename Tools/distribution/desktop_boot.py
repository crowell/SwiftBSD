#!/usr/bin/env python3
"""Run a bsdinstall --desktop disk with Xfce and persistent storage."""
import argparse
import os
from pathlib import Path
import runpy
import secrets
import shutil
import subprocess
import sys
import tempfile

if __package__:
    from .boot_installed import add_cpu_argument, disk_format, runtime
else:
    from boot_installed import add_cpu_argument, disk_format, runtime

ROOT = Path(__file__).resolve().parents[2]


def verify(arch, fs, qemu, firmware, disk, accel, *, online=False, capture=None, controller="virtio", cpus=1):
    """Boot twice using a private overlay, preserving the installed image."""
    disk = disk.resolve(strict=True)
    fmt = disk_format(disk)
    if "," in str(disk):
        raise ValueError("QEMU drive paths cannot contain commas")
    if capture and (capture.exists() or capture.is_symlink()):
        raise ValueError(f"Refusing to overwrite existing capture {capture}")
    smoke = runpy.run_path(str(ROOT / "Arch/uefi/smoke-packages.py"))["smoke"]
    with tempfile.TemporaryDirectory() as directory:
        work = Path(directory)
        overlay = work / "test.qcow2"
        subprocess.run(["qemu-img", "create", "-q", "-f", "qcow2", "-F", fmt,
                        "-b", disk, overlay], check=True)
        args = options(arch, fs, qemu, firmware, overlay, accel, "qcow2", controller=controller, cpus=cpus)
        args.test_online = online
        token = secrets.token_hex(12)
        smoke(args, overlay, token=token)
        smoke(args, overlay, token=token, reopen=True)
        if capture:
            with overlay.with_suffix(".ppm").open("rb") as src, capture.open("xb") as dest:
                shutil.copyfileobj(src, dest)
        print("PASS installed Xfce, terminal pkg install and cold boot persistence")


def options(arch, fs, qemu, firmware, disk, accel, fmt, *, controller="virtio", cpus=1):
    arm = arch == "arm64"
    return argparse.Namespace(arm64=arm, accel=accel, qemu=qemu, controller=controller, cpus=cpus,
                              image=disk, installed=fmt, fs=fs, system=False, cron=False,
                              autostart=True, format="raw", variables=firmware / "edk2-i386-vars.fd",
                              code=firmware / ("edk2-aarch64-code.fd" if arm else "edk2-x86_64-code.fd"))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    add_cpu_argument(parser)
    parser.add_argument("--arch", required=True, choices=("amd64", "arm64"))
    parser.add_argument("image", type=Path, help="installed raw or standalone qcow2 image")
    parser.add_argument("--accel", choices=("tcg", "hvf"), help="match the installed ARM64 kernel")
    parser.add_argument("--controller", choices=("virtio", "ahci", "nvme"), default="virtio",
                        help="disk controller (AHCI and NVMe are amd64 only)")
    parser.add_argument("--qemu")
    parser.add_argument("--firmware", type=Path, default=os.getenv("QEMU_FIRMWARE"))
    group = parser.add_mutually_exclusive_group()
    group.add_argument("--offline", action="store_true", help="disable outbound IPv4 on an interactive boot")
    group.add_argument("--test", action="store_true", help="verify two offline boots on a disposable overlay")
    group.add_argument("--test-online", action="store_true", help="verify with FreeBSD quarterly on the first boot")
    parser.add_argument("--fs", choices=("ufs", "zfs"), help="require this boot filesystem in the test")
    parser.add_argument("--capture", type=Path, help="save the test desktop as a new PPM file")
    args = parser.parse_args()
    if args.arch != "amd64" and args.controller != "virtio":
        parser.error("AHCI and NVMe require --arch amd64")
    qemu, firmware, accel = runtime(args.arch, args.qemu, args.firmware, args.accel)
    disk = args.image.expanduser().resolve(strict=True)
    if args.test or args.test_online:
        verify(args.arch, args.fs, qemu, firmware, disk, accel,
               online=args.test_online, capture=args.capture, controller=args.controller, cpus=args.cpus)
        return 0
    if args.fs or args.capture:
        parser.error("--fs and --capture apply to tests only")
    command = runpy.run_path(str(ROOT / "Arch/uefi/smoke-packages.py"))["command"]
    profile = options(args.arch, None, qemu, firmware, disk, accel, disk_format(disk),
                      controller=args.controller, cpus=args.cpus)
    profile.offline = args.offline
    cmd = command(profile, disk.parent, disk, interactive=True)
    net = "isolated networking" if args.offline else "outbound IPv4"
    print(f"Starting Xfce with a writable disk and {net}. Use /sbin/reboot -pq to shut down.",
          file=sys.stderr, flush=True)
    return subprocess.run(cmd).returncode


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (RuntimeError, ValueError, OSError, subprocess.SubprocessError) as error:
        sys.exit(str(error))
