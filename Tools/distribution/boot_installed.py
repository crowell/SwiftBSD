#!/usr/bin/env python3
"""Boot a SwiftBSD raw or standalone qcow2 disk in a QEMU terminal. Read-only by default."""
import argparse
import os
from pathlib import Path
import platform
import shutil
import struct
import subprocess
import sys


def runtime(arch, qemu=None, firmware=None, accel=None):
    """Find the matching QEMU emulator and EDK2 files, even outside a checkout."""
    arm = arch == "arm64"
    if accel is None:
        accel = ("hvf" if arm and platform.system() == "Darwin" and
                 platform.machine() == "arm64" else "tcg")
    if not arm and accel == "hvf":
        raise ValueError("Use TCG for amd64")
    name = "qemu-system-aarch64" if arm else "qemu-system-x86_64"
    binary = shutil.which(qemu or name)
    if not binary:
        raise ValueError(f"Install {name} or pass its path with --qemu")
    directory = (Path(firmware).expanduser() if firmware else
                 Path(binary).resolve().parents[1] / "share/qemu").resolve()
    required = ["aarch64-code"] if arm else ["x86_64-code", "i386-vars"]
    for name in required:
        path = directory / f"edk2-{name}.fd"
        if not path.is_file():
            raise ValueError(f"Missing regular QEMU firmware file: {path}. Set --firmware DIR.")
    return binary, directory, accel


def disk_format(path):
    # Select the driver explicitly. Never probe a device, follow a qcow2
    # backing chain or let a second file supply external guest data.
    if not path.is_file():
        raise ValueError(f"Expected a regular disk image: {path}")
    with path.open("rb") as source:
        head = source.read(1024)
    if head[:4] == b"QFI\xfb":
        if len(head) < 104:
            raise ValueError("Truncated qcow2 header")
        version, backing, length = struct.unpack_from(">IQI", head, 4)
        if version not in (2, 3):
            raise ValueError("Expected qcow2 version 2 or 3")
        features = struct.unpack_from(">Q", head, 72)[0] if version == 3 else 0
        if backing or length or features & (1 << 2):
            raise ValueError("Use a standalone qcow2 without a backing file or external data")
        return "qcow2"
    if head[510:520] != b"\x55\xaaEFI PART":
        raise ValueError("Expected a GPT raw image or standalone qcow2")
    return "raw"


def boot_command(arch, qemu, firmware, disk, accel, *, interactive=False, network=False, writable=False,
                 controller="virtio"):
    if controller not in ("virtio", "ahci", "nvme"):
        raise ValueError("Unknown disk controller")
    if controller != "virtio" and (arch != "amd64" or not writable):
        raise ValueError("AHCI and NVMe require amd64 and --writable")
    disk = Path(disk).expanduser().resolve(strict=True)
    firmware = Path(firmware).resolve()
    if "," in str(disk) or "," in str(firmware):
        raise ValueError("QEMU drive paths cannot contain commas")
    fmt = disk_format(disk)
    arm = arch == "arm64"
    cmd = [qemu, "-nodefaults", "-display", "none", "-monitor", "none", "-no-reboot",
           "-serial", "mon:stdio" if interactive else "stdio", "-m", "3G" if arm else "2560M",
           "-smp", "1", "-accel", accel]
    if not network:
        cmd += ["-nic", "none"]
    if arm:
        gic = 3 if accel == "hvf" else 2
        cmd += ["-machine", f"virt,gic-version={gic},acpi=off", "-cpu", "host" if accel == "hvf" else "max",
                "-bios", firmware / "edk2-aarch64-code.fd",
                "-global", "virtio-mmio.force-legacy=true", "-device", "virtio-rng-device"]
    else:
        cmd += ["-machine", "q35", "-cpu", "max,-avx,-fsgsbase",
                "-drive", f"if=pflash,format=raw,readonly=on,file={firmware}/edk2-x86_64-code.fd",
                "-drive", f"if=pflash,format=raw,snapshot=on,file={firmware}/edk2-i386-vars.fd"]
    if network:
        net = "virtio-net-device" if arm else "virtio-net-pci,disable-modern=on,addr=0x06"
        cmd += ["-netdev", "user,id=net0", "-device", net + ",netdev=net0"]
    if writable:
        block = "virtio-blk-device" if arm else "virtio-blk-pci,disable-modern=on,addr=0x05"
        if controller == "ahci":
            block = "ide-hd,bus=ide.0"
        elif controller == "nvme":
            block = "nvme,addr=0x07"
        serial = "SwiftBSD-root" if controller == "virtio" else "IntelTestDisk"
        cmd += ["-drive", f"file={disk},format={fmt},if=none,id=root",
                "-device", block + f",drive=root,serial={serial},bootindex=1"]
    else:
        cmd += ["-drive", f"file={disk},format={fmt},if=virtio,readonly=on"]
    return cmd


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--arch", required=True, choices=("amd64", "arm64"))
    parser.add_argument("image", type=Path, help="installed SwiftBSD image")
    parser.add_argument("--accel", choices=("hvf", "tcg"), help="match the installed ARM64 kernel")
    parser.add_argument("--network", action="store_true", help="enable QEMU outbound IPv4 with no port forwards")
    parser.add_argument("--writable", action="store_true", help="attach an installed SwiftBSD disk for persistent writes")
    parser.add_argument("--controller", choices=("virtio", "ahci", "nvme"), default="virtio",
                        help="disk transport for --writable (AHCI and NVMe are amd64 only)")
    parser.add_argument("--qemu", help="path to the QEMU system emulator")
    parser.add_argument("--firmware", type=Path, default=os.getenv("QEMU_FIRMWARE"),
                        help="directory containing QEMU's edk2-*.fd files")
    args = parser.parse_args()
    qemu, firmware, accel = runtime(args.arch, args.qemu, args.firmware, args.accel)
    cmd = boot_command(args.arch, qemu, firmware, args.image, accel, interactive=True,
                       network=args.network, writable=args.writable, controller=args.controller)
    mode = "writable" if args.writable else "read-only"
    net = "outbound IPv4" if args.network else "no network"
    print(f"Starting SwiftBSD with a {mode} disk and {net}. Press Ctrl-A then X to quit.",
          file=sys.stderr, flush=True)
    return subprocess.run(cmd).returncode


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (ValueError, OSError, subprocess.SubprocessError) as error:
        sys.exit(str(error))
