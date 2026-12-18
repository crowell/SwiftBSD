#!/usr/bin/env python3
"""Create a fresh macOS UTM machine for the SwiftBSD installer ISO."""
import argparse
from pathlib import Path
import plistlib
import shutil
import subprocess
import uuid


# UTM 5.0.9 bundle schema and generated arguments:
# https://github.com/utmapp/UTM/blob/v5.0.9/Configuration/UTMQemuConfiguration.swift
# https://github.com/utmapp/UTM/blob/v5.0.9/Configuration/UTMQemuConfiguration%2BArguments.swift
RESOURCES = Path("/Applications/UTM.app/Contents/Resources/qemu")
DISK_IMAGE = "SwiftBSD.qcow2"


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
    extra = ["-serial null", "-netdev user,id=net0"]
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
            "-device virtio-net-pci,disable-modern=on,addr=0x06,netdev=net0",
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


def installer_configuration(arch, name):
    if arch != "amd64":
        raise ValueError("The bsdinstall ISO requires an amd64 machine")
    config = configuration(arch, name)
    config["System"].update(Target="q35", MemorySize=3584)
    # Use the standard VGA device for the firmware GOP mode and the
    # built-in PS/2 keyboard. Keep this root console offline.
    config["Display"][0]["Hardware"] = "VGA"
    config["QEMU"]["MachinePropertyOverride"] = "vmport=off"
    config["QEMU"]["AdditionalArguments"] = [
        "-serial none", "-nic none", "-device virtio-rng-pci",
        "-device virtio-blk-pci,drive=driveSystem,bootindex=1",
    ]
    config["Information"]["Notes"] = (
        "Select the SwiftBSD amd64 bsdinstall ISO in the CD drive. Install to the new "
        "virtual disk. Shut down and eject the ISO before starting the installed system. "
        "This is an experimental read-only text login. The root password is empty."
    )
    return config


def create(arch, output, resources=RESOURCES, *, bsdinstall=False):
    if output.suffix != ".utm":
        raise ValueError("choose a new directory ending in .utm")
    profile = installer_configuration if bsdinstall else configuration
    config = profile(arch, output.stem)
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
        subprocess.run(["qemu-img", "create", "-q", "-f", "qcow2", disk, "32G"], check=True)
        with (output / "config.plist").open("xb") as stream:
            plistlib.dump(config, stream)
    except BaseException:
        shutil.rmtree(output)
        raise


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("arch", choices=("arm64", "amd64"))
    parser.add_argument("output", type=Path, metavar="DEST.utm")
    parser.add_argument("--resources", type=Path, default=RESOURCES,
                        help="UTM.app/Contents/Resources/qemu directory")
    parser.add_argument("--bsdinstall", action="store_true",
                        help="configure for the amd64 FreeBSD-based text installer")
    args = parser.parse_args()
    try:
        create(args.arch, args.output, args.resources, bsdinstall=args.bsdinstall)
    except (ValueError, OSError, subprocess.CalledProcessError) as error:
        parser.error(str(error))
    print(f"Open {args.output} in UTM and select the {args.arch} installer ISO in the CD drive.")


if __name__ == "__main__":
    main()
