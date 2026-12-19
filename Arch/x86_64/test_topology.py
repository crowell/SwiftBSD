"""Run from the checkout with python3 -B Arch/x86_64/test_topology.py."""
import argparse
from pathlib import Path
import subprocess
import sys
import tempfile

sys.path.insert(0, "Tools/distribution")
from boot_installed import runtime


def build(directory):
    tools = Path(".tools/swift/usr/bin")
    prefix = str(tools) + "/" if (tools / "clang").is_file() else ""
    objects = [directory / (name + ".o") for name in ("entry", "smp", "time")]
    subprocess.run(["make", "-f", "Arch/x86_64/Makefile", f"OUT={directory}", *objects], check=True)
    test = directory / "topology.o"
    elf = directory / "topology.elf"
    image = directory / "topology.img"
    subprocess.run([prefix + "clang", "-target", "x86_64-none-none-elf", "-IArch", "-ffreestanding",
                    "-mno-red-zone", "-O2", "-Wall", "-Werror", "-c", "Arch/x86_64/test_topology.c",
                    "-o", test], check=True)
    subprocess.run([prefix + "ld.lld", "-T", "Arch/x86_64/kernel.ld", "--gc-sections",
                    "-o", elf, *objects, test], check=True)
    subprocess.run([prefix + "llvm-objcopy", "-O", "binary", elf, directory / "topology.bin"], check=True)
    subprocess.run(["make", "-f", "Arch/uefi/Makefile", f"OUT={directory}", image], check=True)
    return image


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--qemu")
    parser.add_argument("--firmware")
    args = parser.parse_args()
    qemu, fw, _ = runtime("amd64", args.qemu, args.firmware)
    Path(".build").mkdir(exist_ok=True)
    with tempfile.TemporaryDirectory(dir=".build") as temp:
        image = build(Path(temp))
        sockets = "maxcpus=6,sockets=2,cores=3,threads=1"
        # Three cores per package leave APIC ID 3 unused. Check both a
        # partially populated machine and a machine above the worker cap.
        for topology, extra, ids in [
                ("1", "", "0"), ("4", "", "0 1 2 3"),
                ("4," + sockets, "", "0 1 2 4"), ("6," + sockets, "", "0 1 2 4"),
                ("4", ",-hypervisor", "0")]:
            cmd = [qemu, "-machine", "q35", "-cpu", "max,-avx,-fsgsbase" + extra, "-accel", "tcg",
                   "-smp", topology, "-m", "1G", "-display", "none", "-monitor", "none",
                   "-serial", "stdio", "-nic", "none", "-no-reboot", "-device",
                   "isa-debug-exit,iobase=0xf4,iosize=4",
                   "-drive", f"if=pflash,format=raw,readonly=on,file={fw}/edk2-x86_64-code.fd",
                   "-drive", f"if=pflash,format=raw,snapshot=on,file={fw}/edk2-i386-vars.fd",
                   "-drive", f"if=ide,format=raw,snapshot=on,file={image}"]
            result = subprocess.run(cmd, capture_output=True, timeout=60)
            if result.returncode != 33 or ("APIC IDs " + ids).encode() not in result.stdout.splitlines():
                print((result.stdout + result.stderr).decode(errors="replace"))
                raise SystemExit(f"unexpected APIC mapping for {topology}{extra}, QEMU status {result.returncode}")
            print(f"PASS {topology}{extra} APIC IDs {ids}")


if __name__ == "__main__":
    main()
