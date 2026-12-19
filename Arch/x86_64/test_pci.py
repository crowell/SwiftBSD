"""Exercise read-only PCI discovery with isolated Intel Ethernet endpoints.

The 82540EM and 82576 are unrelated to i915 and iwlwifi. Every function
must be visible and none may match. The driver contract tests cover
positive IDs that QEMU cannot emulate.
"""
import argparse
from pathlib import Path
import re
import subprocess


def resources(lines):
    # Firmware chooses the addresses. Validate the register types and
    # model-specific apertures without assuming a particular BIOS layout.
    expected = {
        (0x30, 0): ("mem32", 131072), (0x30, 1): ("io", 64),
        (0x31, 0): ("mem32", 131072), (0x31, 1): ("io", 64),
        (0x118, 0): ("mem32", 131072), (0x118, 1): ("mem32", 131072),
        (0x118, 2): ("io", 32), (0x118, 3): ("mem64", 16384),
    }
    limits = {"io": 1 << 16, "mem32": 1 << 32, "mem64": 1 << 64}
    ports, memory = [], []
    for line in lines:
        if not line.startswith(b"PCI BAR "):
            continue
        match = re.fullmatch(rb"PCI BAR bdf=(0x[0-9a-f]+) slot=(0x[0-9a-f]+) "
                             rb"(mem32|mem64|io) base=(0x[0-9a-f]+) assigned", line)
        if not match:
            return False
        key = int(match[1], 16), int(match[2], 16)
        if key not in expected:
            return False
        space, size = expected.pop(key)
        base = int(match[4], 16)
        if match[3].decode() != space or base == 0 or base % size:
            return False
        if base + size > limits[space]:
            return False
        others = ports if space == "io" else memory
        if any(base < end and start < base + size for start, end in others):
            return False
        others.append((base, base + size))
    return not expected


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
        model = "igb" if index == 2 else "e1000"
        command += ["-netdev", f"hubport,id=n{index},hubid=0", "-device",
                    f"{model},{endpoint},netdev=n{index},romfile="]
    result = subprocess.run(command, capture_output=True, timeout=60)
    lines = result.stdout.splitlines()
    found = [line for line in lines if line.startswith((b"PCI unmatched ", b"PCI candidate "))]
    expected = [f"PCI unmatched bdf={bdf:#x} id=0x100e8086 subsystem=0x11001af4".encode()
                for bdf in (0x30, 0x31)]
    expected.append(b"PCI unmatched bdf=0x118 id=0x10c98086 subsystem=0x11001af4")
    if (result.returncode or found != expected or b"Intel PCI scan devices=0x8 matches=0x0" not in lines
            or b"Driver bus checks passed" not in lines or not resources(lines)):
        print((result.stdout + result.stderr).decode(errors="replace"))
        raise SystemExit(f"Intel PCI discovery failed (QEMU status {result.returncode})")
    print("PASS Intel PCI discovery, bridge routing, I/O and 32/64-bit memory BARs, no false matches")


if __name__ == "__main__":
    main()
