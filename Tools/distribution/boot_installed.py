#!/usr/bin/env python3
"""Boot a SwiftBSD raw or standalone qcow2 disk in a QEMU terminal. Read-only by default."""
import argparse
import os
from pathlib import Path
import platform
import shutil
import stat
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


def fingerprint(info):
    return info.st_dev, info.st_ino, info.st_size, info.st_mtime_ns, info.st_ctime_ns


def source(path):
    path = path.expanduser()
    path = path.parent.resolve(strict=True) / path.name
    if Path("/dev") in path.parents or not stat.S_ISREG(path.lstat().st_mode):
        raise ValueError("Use a regular raw or standalone qcow2 file, without symlinks")
    return path


def image_format(path):
    kind = path.suffix.lower().lstrip(".")
    if kind not in ("raw", "qcow2"):
        raise ValueError("Use a .raw or .qcow2 image")
    return kind


def stage(image, private, *, guard=None):
    # Keep the source away from both QEMU and qemu-img. Check the opened
    # regular file against the original inode and reject a changing input.
    info = image.lstat()
    if not stat.S_ISREG(info.st_mode):
        raise ValueError("Expected a regular disk image")
    original = fingerprint(info)
    flags = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK
    with os.fdopen(os.open(image, flags), "rb") as src, private.open("xb") as dst:
        info = os.fstat(src.fileno())
        if not stat.S_ISREG(info.st_mode) or fingerprint(info) != original:
            raise ValueError("The input image changed before copying")
        if guard:
            guard(image, src.fileno())
        # Preserve large empty regions of raw desktop images.
        blank = bytes(2 << 20)
        remaining = info.st_size
        while remaining:
            data = src.read(min(remaining, len(blank)))
            if not data:
                raise ValueError("Truncated source image")
            if data == blank:
                dst.seek(len(data), os.SEEK_CUR)
            else:
                dst.write(data)
            remaining -= len(data)
        dst.truncate(info.st_size)
        if guard:
            guard(image, src.fileno())
        if fingerprint(os.fstat(src.fileno())) != original:
            raise ValueError("Power off the guest before copying its disk")
    return original


def standalone(path, expected):
    # disk_format checks backing offsets and the external-data bit before
    # any image-driver call. Also reject external-data extensions even when
    # a malformed header failed to declare the incompatible feature.
    if disk_format(path) != expected:
        raise ValueError("Image contents and filename extension disagree")
    if expected == "raw":
        return
    with path.open("rb") as file:
        head = file.read(104)
        version = struct.unpack_from(">I", head, 4)[0]
        shift = struct.unpack_from(">I", head, 20)[0]
        offset = 72 if version == 2 else struct.unpack_from(">I", head, 100)[0]
        if not 9 <= shift <= 21 or offset < (72 if version == 2 else 104) or offset % 8:
            raise ValueError("Invalid qcow2 header")
        while offset <= (1 << shift) - 8:
            file.seek(offset)
            extension = file.read(8)
            if len(extension) != 8:
                break
            magic, size = struct.unpack(">II", extension)
            if magic == 0:
                return
            if magic == 0x44415441:
                raise ValueError("External qcow2 data files are not supported")
            offset += 8 + ((size + 7) & ~7)
    raise ValueError("Incomplete qcow2 header extensions")


CPU_COUNTS = range(1, 5)


def add_cpu_argument(parser):
    parser.add_argument("--cpus", type=int, choices=CPU_COUNTS, default=1,
                        help="number of virtual CPUs (default 1)")


def boot_command(arch, qemu, firmware, disk, accel, *, interactive=False, network=False, writable=False,
                 controller="virtio", graphics=False, usb=None, cpus=1):
    if type(cpus) is not int or cpus not in CPU_COUNTS:
        raise ValueError("Expected 1 to 4 virtual CPUs")
    if usb is not None and (not graphics or usb not in ("utm", "xhci")):
        raise ValueError("USB input needs --graphics and a supported USB controller")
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
           "-serial", "mon:stdio" if interactive else "stdio", "-m", "3G" if arm else ("3584M" if graphics else "2560M"),
           "-smp", str(cpus), "-accel", accel]
    if graphics:
        # Headless validation uses the same devices as an interactive
        # launch. Leave serial connected for rc and Xorg diagnostics.
        if interactive:
            display = cmd.index("-display")
            del cmd[display:display + 2]
        if arm:
            if not usb:
                cmd += ["-device", "virtio-keyboard-device", "-device", "virtio-tablet-device"]
            cmd += ["-device", "ramfb"]
        else:
            cmd += ["-device", "VGA"]
    if not network:
        cmd += ["-nic", "none"]
    if arm:
        gic = 3 if accel == "hvf" else 2
        cmd += ["-machine", f"virt,gic-version={gic},acpi=off", "-cpu", "host" if accel == "hvf" else "max",
                "-bios", firmware / "edk2-aarch64-code.fd",
                "-global", "virtio-mmio.force-legacy=true", "-device", "virtio-rng-device"]
    else:
        machine = "q35,vmport=off,i8042=off" if usb else "q35"
        cmd += ["-machine", machine, "-cpu", "max,-avx,-fsgsbase",
                "-drive", f"if=pflash,format=raw,readonly=on,file={firmware}/edk2-x86_64-code.fd",
                "-drive", f"if=pflash,format=raw,snapshot=on,file={firmware}/edk2-i386-vars.fd"]
    if usb:
        # UTM 5.0.9 usbArguments with PS/2 off. Also cover explicit qemu-xhci.
        if usb == "xhci":
            cmd += ["-device", "qemu-xhci,id=usb-bus"]
        elif arm:
            cmd += ["-device", "nec-usb-xhci,id=usb-bus"]
        else:
            cmd += ["-usb"]
        for device in ("usb-tablet", "usb-mouse", "usb-kbd"):
            cmd += ["-device", device + ",bus=usb-bus.0"]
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
    parser.add_argument("--graphics", action="store_true", help="show the local console and enable startx devices")
    parser.add_argument("--usb", choices=("utm", "xhci"), help="use only USB input with --graphics")
    parser.add_argument("--network", action="store_true", help="enable QEMU outbound IPv4 with no port forwards")
    parser.add_argument("--writable", action="store_true", help="attach an installed SwiftBSD disk for persistent writes")
    parser.add_argument("--controller", choices=("virtio", "ahci", "nvme"), default="virtio",
                        help="disk transport for --writable (AHCI and NVMe are amd64 only)")
    parser.add_argument("--qemu", help="path to the QEMU system emulator")
    parser.add_argument("--firmware", type=Path, default=os.getenv("QEMU_FIRMWARE"),
                        help="directory containing QEMU's edk2-*.fd files")
    add_cpu_argument(parser)
    args = parser.parse_args()
    qemu, firmware, accel = runtime(args.arch, args.qemu, args.firmware, args.accel)
    cmd = boot_command(args.arch, qemu, firmware, args.image, accel, interactive=True,
                       network=args.network, writable=args.writable, controller=args.controller,
                       graphics=args.graphics, usb=args.usb, cpus=args.cpus)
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
