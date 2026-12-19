#!/usr/bin/env python3
"""Create a fresh macOS UTM machine for a SwiftBSD installer or installed console disk.

For an older VM stuck at the PS/2 keyboard warning, enable “Force PS/2 controller” in
UTM first. To recover into a separate VM, power off the original completely
and run this with boot_installed.py alongside utm.py and qemu-img installed.

  python3 utm.py arm64 Full.utm --installed SwiftBSD-arm64-hvf-ufs.raw --network
  python3 utm.py amd64 New.utm --recover "Virtual Machine.utm"

Recovery copies one standalone disk, starts with fresh EFI variables and
does not change the original VM. Never use a suspended VM as the source.
"""
import argparse
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import sys
import tempfile
import uuid


# UTM 5.0.9 bundle schema and generated arguments:
# https://github.com/utmapp/UTM/blob/v5.0.9/Configuration/UTMQemuConfiguration.swift
# https://github.com/utmapp/UTM/blob/v5.0.9/Configuration/UTMQemuConfiguration%2BArguments.swift
RESOURCES = Path("/Applications/UTM.app/Contents/Resources/qemu")
DISK_IMAGE = "SwiftBSD.qcow2"
USER_NETDEV = "-netdev user,id=net0"
AMD64_NIC = "-device virtio-net-pci,disable-modern=on,addr=0x06,netdev=net0"


def configuration(arch, name):
    arm = arch == "arm64"
    # UTM's VirtIO interface adds a disk serial and uses PCI on both machines.
    # Interface None keeps its managed -drive (id=drive<Identifier>), leaving
    # the front end to us. No ImageName makes the CD ejectable through UTM.
    # UTM gives the first CD bootindex 0. SCSI preserves its 2048-byte blocks
    # on ARM, where EDK2 reports USB storage as writable.
    cd = {"Identifier": "Installer", "ImageType": "CD", "ReadOnly": True,
          "Interface": "SCSI" if arm else "IDE", "InterfaceVersion": 1}
    disk = {"Identifier": "System", "ImageType": "Disk", "ReadOnly": False,
            "ImageName": DISK_IMAGE, "Interface": "None", "InterfaceVersion": 1}

    # Keep the UART (the amd64 loader probes COM1) without a second window.
    extra = ["-serial null", USER_NETDEV]
    if arm:
        # EDK2 reads the USB keyboard. SwiftBSD uses the virtio inputs.
        extra += [
            "-global virtio-mmio.force-legacy=true",
            "-device qemu-xhci,id=xhci",
            "-device usb-kbd,bus=xhci.0",
            "-device virtio-blk-device,drive=driveSystem,bootindex=1",
            "-device virtio-net-device,netdev=net0",
            "-device virtio-rng-device",
            "-device virtio-keyboard-device",
            "-device virtio-tablet-device",
        ]
    else:
        # UTM disables vmport by default. SwiftBSD needs that port for the
        # absolute pointer and the PS/2 controller for the keyboard.
        extra += [
            "-device virtio-blk-pci,disable-modern=on,addr=0x05,drive=driveSystem,bootindex=1",
            AMD64_NIC,
        ]

    return {
        "Backend": "QEMU",
        "ConfigurationVersion": 4,
        "Information": {
            "Name": name, "UUID": str(uuid.uuid4()).upper(), "IconCustom": False,
            "Notes": f"Select the SwiftBSD {arch} installer ISO in the CD drive before starting. "
                     "After installation, power off, eject the ISO and start the VM again.",
        },
        "System": {
            "Architecture": "aarch64" if arm else "x86_64",
            "Target": "virt" if arm else "pc",
            "CPU": "default" if arm else "max",
            "CPUFlagsAdd": [], "CPUFlagsRemove": [] if arm else ["avx", "fsgsbase"],
            "CPUCount": 1, "ForceMulticore": False, "JITCacheSize": 0,
            "MemorySize": 7168 if arm else 6144,
        },
        "QEMU": {
            "Hypervisor": arm, "UEFIBoot": True, "PS2Controller": not arm,
            "BalloonDevice": False, "RNGDevice": False, "TPMDevice": False,
            "DebugLog": False, "RTCLocalTime": False,
            "MachinePropertyOverride": "gic-version=3,acpi=off" if arm else "max-ram-below-4g=3G,vmport=on",
            "AdditionalArguments": extra,
        },
        "Input": {"UsbBusSupport": "Disabled", "UsbSharing": False, "MaximumUsbShare": 0},
        # ARM EDK2 displays the installer on UTM's combined adapter, then
        # SwiftBSD takes over the same window using its ramfb interface.
        "Display": [{
            "Hardware": "virtio-ramfb" if arm else "ramfb",
            "DynamicResolution": False, "NativeResolution": False,
            "UpscalingFilter": "Linear", "DownscalingFilter": "Linear",
        }],
        "Drive": [cd, disk],
        "Network": [], "Serial": [], "Sound": [],
        "Sharing": {"DirectoryShareMode": "None", "DirectoryShareReadOnly": True,
                    "ClipboardSharing": False},
    }


def installed_arm64_configuration(name, *, network=False):
    """NativeLogin ARM64 HVF, with the same USB and disk layout as boot_installed."""
    config = configuration("arm64", name)
    config["System"].update(MemorySize=3072, CPUCount=4)
    config["Drive"] = [config["Drive"][1]]
    config["Input"]["UsbBusSupport"] = "3.0"
    # UTM supplies the keyboard, mouse and tablet on its NEC xHCI bus.
    # Keep VirtIO off PCI, and identify the installed root for writable mounts.
    net = [USER_NETDEV, "-device virtio-net-device,netdev=net0"] if network else ["-nic none"]
    config["QEMU"]["AdditionalArguments"] = [
        "-serial null", "-global virtio-mmio.force-legacy=true",
        "-device virtio-rng-device", *net,
        "-device virtio-blk-device,drive=driveSystem,serial=SwiftBSD-root,bootindex=1",
    ]
    config["Information"]["Notes"] = (
        "SwiftBSD ARM64 HVF installed system. Boot directly without an ISO. "
        "Log in on the graphical console and run startx if Xorg and Xfce are installed."
        + (" Outbound QEMU networking is enabled without port forwarding." if network
           else " Networking is disabled.")
    )
    return config


def installer_configuration(arch, name, *, installed=False, network=False):
    if arch != "amd64":
        raise ValueError("The bsdinstall console profile requires an amd64 machine")
    config = configuration(arch, name)
    config["System"].update(Target="q35", MemorySize=3584)
    # New installations use UTM's USB HID devices. A recovery disk
    # can predate USB support, so retain PS/2 for that path.
    if not installed:
        config["QEMU"]["PS2Controller"] = False
        config["Input"]["UsbBusSupport"] = "3.0"
    config["Display"][0]["Hardware"] = "VGA"
    config["QEMU"]["MachinePropertyOverride"] = "vmport=off"
    # The installed kernel verifies both slot 5 and the disk serial before
    # mounting VirtIO read/write. Auto-placement varies with USB and NICs.
    device = ("ide-hd,bus=ide.0" if installed else
              "virtio-blk-pci,disable-modern=on,addr=0x05,serial=SwiftBSD-root")
    net = [USER_NETDEV, AMD64_NIC] if network else ["-nic none"]
    config["QEMU"]["AdditionalArguments"] = [
        "-serial none", *net, "-device virtio-rng-pci",
        f"-device {device},drive=driveSystem,bootindex=1",
    ]
    if installed:
        config["Drive"] = [config["Drive"][1]]
        config["Information"]["Notes"] = (
            "SwiftBSD amd64 console with a private copy of your installed SATA disk. "
            "Start directly without an ISO. Use the built-in PS/2 keyboard and VGA display."
        )
    else:
        config["Information"]["Notes"] = (
            "Select the SwiftBSD amd64 bsdinstall ISO in the CD drive. Install to the new "
            "virtual disk. Shut down and eject the ISO before starting the installed system. "
            "Leave USB input enabled. Log in as root with an empty password. "
            "For a desktop use UFS, then pkg install xorg xfce and run startx."
        )
    config["Information"]["Notes"] += (
        " QEMU user networking is enabled without port forwarding." if network else " Networking is disabled."
    )
    return config


def bundle_disk(bundle):
    """Read just the managed disk name. Never import user arguments or EFI state."""
    data = bundle / "Data"
    config = bundle / "config.plist"
    if (bundle.is_symlink() or data.is_symlink() or config.is_symlink()
            or not config.is_file()):
        raise ValueError("Expected a local UTM bundle without symlinks")
    try:
        with config.open("rb") as stream:
            settings = plistlib.load(stream)
        if settings["Backend"] != "QEMU" or settings["System"]["Architecture"] != "x86_64":
            raise ValueError("Expected an x86_64 QEMU VM")
        disk, = [d for d in settings["Drive"] if d["ImageType"] == "Disk"]
        name = disk["ImageName"]
        if not name or Path(name).name != name or name == "..":
            raise ValueError("Invalid image name")
    except (ValueError, KeyError, TypeError, plistlib.InvalidFileException) as error:
        raise ValueError("Choose an x86_64 QEMU .utm with one internal disk or pass the disk file") from error
    return data / name


def require_idle(image, fd):
    import fcntl

    if os.fstat(fd).st_nlink != 1:
        raise ValueError("Use a disk image without hard links")
    try:
        fcntl.flock(fd, fcntl.LOCK_SH | fcntl.LOCK_NB)
        fcntl.lockf(fd, fcntl.LOCK_SH | fcntl.LOCK_NB)
    except OSError as error:
        raise ValueError("Cannot lock the disk. Power off the VM and close the disk first.") from error
    if sys.platform == "darwin":
        # QEMU on macOS can run without advisory locks. Require lsof to see
        # our own descriptor and nobody else holding this exact file open.
        result = subprocess.run(["/usr/sbin/lsof", "-Fp", "--", image], capture_output=True)
        owners = {line for line in result.stdout.splitlines() if line.startswith(b"p")}
        if result.returncode or owners != {f"p{os.getpid()}".encode()}:
            raise ValueError("Cannot confirm the disk is idle. Power off the VM and close the disk first.")


def recover_disk(image, disk):
    if __package__:
        from . import boot_installed as images
    else:
        import boot_installed as images

    image = images.source(image)
    fmt = images.image_format(image)
    with tempfile.TemporaryDirectory(dir=disk.parent) as tmp:
        private = disk if fmt == "qcow2" else Path(tmp) / "source.raw"
        original = images.stage(image, private, guard=require_idle)
        images.standalone(private, fmt)
        if fmt == "raw":
            subprocess.run(["qemu-img", "convert", "-f", fmt, "-O", "qcow2", private, disk], check=True)
            subprocess.run(["qemu-img", "compare", "-q", "-f", fmt, "-F", "qcow2", private, disk], check=True)
        subprocess.run(["qemu-img", "check", "-q", "-f", "qcow2", disk], check=True)
        header = Path(tmp) / "gpt.raw"
        subprocess.run(["qemu-img", "dd", "-f", "qcow2", "-O", "raw", "bs=512", "count=2",
                        f"if={disk}", f"of={header}"], check=True)
        images.standalone(header, "raw")
        if images.fingerprint(image.lstat()) != original:
            raise ValueError("The source disk changed. Power off the VM and try again.")


def create(arch, output, resources=RESOURCES, *, bsdinstall=False, recover=None, installed=None, network=False):
    if output.suffix != ".utm":
        raise ValueError("choose a new directory ending in .utm")
    if sum((bsdinstall, recover is not None, installed is not None)) > 1:
        raise ValueError("Choose one source mode")
    source = installed if installed is not None else recover
    if source is not None:
        if any(p.suffix.lower() == ".utm" for p in output.resolve().parents):
            raise ValueError("Create the new VM outside any existing .utm bundle")
        source = source.expanduser()
        if installed is not None:
            if arch != "arm64" or source.suffix.lower() not in (".qcow2", ".raw"):
                raise ValueError("--installed needs a standalone ARM64 HVF NativeLogin .raw or .qcow2")
            config = installed_arm64_configuration(output.stem, network=network)
        else:
            config = installer_configuration(arch, output.stem, installed=True, network=network)
            if source.suffix.lower() == ".utm":
                source = bundle_disk(source)
    elif bsdinstall:
        config = installer_configuration(arch, output.stem, network=network)
    else:
        if network:
            raise ValueError("--network applies only to --bsdinstall or --recover or --installed")
        config = configuration(arch, output.stem)
    variables = resources / ("edk2-arm-vars.fd" if arch == "arm64" else "edk2-i386-vars.fd")
    output = output.absolute()
    output.mkdir(mode=0o700)
    try:
        data = output / "Data"
        data.mkdir()
        shutil.copyfile(variables, data / "efi_vars.fd")
        # UTM probes the disk format. A probed raw image can reject writes
        # to sector zero, where the installer puts the protective MBR.
        disk = data / DISK_IMAGE
        if source is None:
            subprocess.run(["qemu-img", "create", "-q", "-f", "qcow2", disk, "32G"], check=True)
        else:
            recover_disk(source, disk)
        with (output / "config.plist").open("xb") as stream:
            plistlib.dump(config, stream)
    except BaseException:
        shutil.rmtree(output)
        raise


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("arch", choices=("arm64", "amd64"))
    parser.add_argument("output", type=Path, metavar="DEST.utm")
    parser.add_argument("--resources", type=Path, default=RESOURCES,
                        help="UTM.app/Contents/Resources/qemu directory")
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--bsdinstall", action="store_true",
                      help="configure for the amd64 FreeBSD-based text installer")
    mode.add_argument("--installed", type=Path, metavar="DISK",
                      help="copy a powered-off ARM64 HVF NativeLogin .qcow2 or .raw into a four-CPU VM")
    mode.add_argument("--recover", type=Path, metavar="SOURCE",
                      help="copy a powered-off amd64 SwiftBSD console .utm, .qcow2 or .raw into a new VM")
    parser.add_argument("--network", action="store_true",
                        help="enable outbound QEMU networking without port forwarding for --bsdinstall, "
                             "--recover or --installed (offline by default)")
    args = parser.parse_args()
    try:
        create(args.arch, args.output, args.resources, bsdinstall=args.bsdinstall, recover=args.recover,
               installed=args.installed, network=args.network)
    except (ValueError, OSError, subprocess.CalledProcessError) as error:
        parser.error(str(error))
    if args.recover is not None or args.installed is not None:
        print(f"Open {args.output} in UTM and start it without an ISO. The original disk is unchanged.")
    else:
        print(f"Open {args.output} in UTM and select the {args.arch} installer ISO in the CD drive.")


if __name__ == "__main__":
    main()
