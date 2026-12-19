"""Exercise read-only PCI discovery with isolated Intel Ethernet endpoints.

The 82540EM is not an i915 display or an iwlwifi radio. Every function
must be visible and none may match. The underlying driver contract tests
cover positive IDs that QEMU cannot emulate.
"""
import argparse
from pathlib import Path
import subprocess


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("image", type=Path)
    parser.add_argument("--qemu", default="qemu-system-x86_64")
    args = parser.parse_args()
    image = args.image.resolve(strict=True)
    if "," in str(image) or not image.is_file():
        parser.error("expected a regular BIOS image with no commas in its path")
    command = [
        args.qemu, "-machine", "pc", "-cpu", "max,-avx,-fsgsbase", "-accel", "tcg",
        "-m", "768M", "-smp", "1", "-nodefaults", "-display", "none", "-monitor", "none",
        "-serial", "stdio", "-no-reboot", "-drive", f"file={image},format=raw,if=ide,snapshot=on",
        "-device", "pci-bridge,id=bridge,bus=pci.0,addr=0x8,chassis_nr=1",
    ]
    # Two functions at 00:06 and a third endpoint at 01:03.0. The virtual
    # hub is internal to this QEMU process and has no host network backend.
    endpoints = ("bus=pci.0,addr=0x6.0,multifunction=on", "bus=pci.0,addr=0x6.1",
                 "bus=bridge,addr=0x3")
    for index, endpoint in enumerate(endpoints):
        command += ["-netdev", f"hubport,id=n{index},hubid=0", "-device",
                    f"e1000,{endpoint},netdev=n{index},romfile="]
    result = subprocess.run(command, capture_output=True, timeout=60)
    lines = result.stdout.splitlines()
    found = [line for line in lines if line.startswith((b"PCI unmatched ", b"PCI candidate "))]
    expected = [f"PCI unmatched bdf={bdf:#x} id=0x100e8086 subsystem=0x11001af4".encode()
                for bdf in (0x30, 0x31, 0x118)]
    if (result.returncode or found != expected or b"Intel PCI scan devices=0x8 matches=0x0" not in lines
            or b"Driver bus checks passed" not in lines):
        print((result.stdout + result.stderr).decode(errors="replace"))
        raise SystemExit(f"Intel PCI discovery failed (QEMU status {result.returncode})")
    print("PASS Intel PCI discovery, multifunction and bridge routing, no false matches")


if __name__ == "__main__":
    main()
