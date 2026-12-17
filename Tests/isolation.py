"""Run synthetic EL0/ring 3 fixtures in disposable copies of built QEMU images.

Each guest first checks the FreeBSD syscall result and carry conventions,
three EFAULT cases and rejection of RWX mmap. It then attempts one forbidden
access. Only a user permission fault with the right PC and address passes.
"""
import argparse
from pathlib import Path
import re
import shutil
import struct
import subprocess
import tempfile


SUCCESS = {"PREEMPT": "SPIN_STARTED", "REGISTERS": "REGISTERS_OK",
           "SOCKETPAIR": "SOCKETPAIR_OK", "COW": "COW_OK"}
BUILD = Path(".build")
RX = 0x200000
RW = RX + 4096
HEADER = struct.Struct("<16sHHIQQQIHHHHHH")
LOAD = struct.Struct("<IIQQQQQQ")
ENTRY = RX + HEADER.size + 2 * LOAD.size
FAULT = re.compile(r"PROBE_SYSCALL_OK\nFAIL user fault ESR=(0x\w+) PC=(0x\w+) FAR=(0x\w+)")


def tool(name):
    local = Path(".tools/swift/usr/bin") / name
    return str(local) if local.is_file() else name


def fixture(args, directory, arch, mode, supervisor, target):
    arm = arch == "arm64"
    triple = "aarch64-none-none-elf" if arm else "x86_64-none-none-elf"
    obj, raw = directory / "probe.o", directory / "probe.bin"
    source = mode.lower() + "-" + arch if mode in SUCCESS else arch
    subprocess.run([args.clang, "-target", triple, "-c", f"Tests/Isolation/{source}.S",
                    f"-D{mode}", f"-DSUPERVISOR={supervisor}", f"-DTARGET={target}",
                    f"-DRX_PAGE={RX}", f"-DRW_PAGE={RW}", "-o", obj], check=True)
    subprocess.run([args.objcopy, "-O", "binary", "-j", ".text", obj, raw], check=True)
    text = raw.read_bytes()
    # The assembler supplies the exact PC offset, independent of code size.
    access, = struct.unpack_from("<I", text, len(text) - 4)
    if not access < len(text) - 4 <= RW - ENTRY:
        raise ValueError("bad probe layout")
    elf = bytearray(8192)
    HEADER.pack_into(elf, 0, b"\x7fELF\x02\x01\x01\x09", 2, 183 if arm else 62, 1,
                     ENTRY, HEADER.size, 0, 0, HEADER.size, LOAD.size, 2, 0, 0, 0)
    LOAD.pack_into(elf, HEADER.size, 1, 5, 0, RX, RX, 4096, 4096, 4096)
    LOAD.pack_into(elf, HEADER.size + LOAD.size, 1, 6, 4096, RW, RW, 4096, 4096, 4096)
    elf[ENTRY - RX:ENTRY - RX + len(text) - 4] = text[:-4]
    # If data was executable, BRK/UD2 would give a different exception.
    elf[4096:4100] = b"\x00\x00\x20\xd4" if arm else b"\x0f\x0b\x0f\x0b"
    return elf, RW if mode == "EXEC_DATA" else ENTRY + access


def permission_fault(arch, mode, syndrome):
    execute = mode == "EXEC_DATA"
    write = mode.startswith("WRITE")
    if arch == "arm64":
        # Lower EL instruction/data abort, permission fault at level 2 or 3.
        return (syndrome >> 26 == (0x20 if execute else 0x24)
                and syndrome & 63 in (14, 15)
                and (execute or bool(syndrome & 64) == write))
    # amd64 switch.S packs bit 63, #PF error bits (user + present) and vector.
    error = 5 | (16 if execute else 2 if write else 0)
    return syndrome == (1 << 63) | (error << 8) | 14


def run(args, arch, directory):
    arm = arch == "arm64"
    source = BUILD if arm else BUILD / "x86_64"
    original = source / ("kernel.elf" if arm else "SwiftBSD.img")
    qemu = args.qemu or shutil.which("qemu-system-aarch64" if arm else "qemu-system-x86_64")
    command = [qemu or source / "utm-qemu", "-accel", "tcg", "-smp", "1", "-nic", "none",
               "-monitor", "none", "-display", "none", "-serial", "stdio", "-no-reboot"]
    test = directory / ("synthetic.elf" if arm else "synthetic.img")
    if arm:
        command += ["-machine", "virt", "-cpu", "max", "-m", "512M", "-kernel", test]
    else:
        command += ["-machine", "pc", "-cpu", "max,-avx,-fsgsbase", "-m", "768M",
                    "-drive", f"file={test},format=raw,if=ide,snapshot=on"]

    # Find the exact bundled payload once. No linker or BIOS offsets, and
    # neither the original kernel image nor the release binary is writable.
    image = bytearray(original.read_bytes())
    rescue = (source / "rescue").read_bytes()
    pos = image.find(rescue)
    if len(rescue) < 8192 or pos < 0 or image.find(rescue, pos + 1) >= 0:
        raise ValueError(f"expected one copy of {source}/rescue in {original}")
    image[pos:pos + len(rescue)] = bytes(len(rescue))
    # Supervisor-only virtual alias of the probe's RW page in Memory.swift.
    supervisor = (0x58000000 if arm else 0x80000000) + RW
    modes = [("READ_KERNEL", supervisor), ("WRITE_KERNEL", supervisor),
             ("WRITE_TEXT", RX), ("EXEC_DATA", RW)]
    modes.extend([("COW", 0), ("PREEMPT", 0), ("SOCKETPAIR", 0)])
    if not arm:
        modes.append(("REGISTERS", 0))
    for mode, target in modes:
        elf, pc = fixture(args, directory, arch, mode, supervisor, target)
        image[pos:pos + len(elf)] = elf
        test.write_bytes(image)
        guest = subprocess.run(command, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                               stderr=subprocess.STDOUT, timeout=30)
        log = guest.stdout.decode(errors="replace").replace("\r", "")
        if mode in SUCCESS:
            expected = SUCCESS[mode]
            if (guest.returncode or expected + "\nexit=0x0" not in log or
                    "FAIL " in log or not log.endswith("exit=0x0\n")):
                raise SystemExit(f"Failed {arch} user-mode check {mode}\n{log}")
            print(f"PASS synthetic {arch} {mode}", flush=True)
            continue
        match = FAULT.search(log)
        if match:
            syndrome, actual_pc, address = (int(value, 16) for value in match.groups())
            if (guest.returncode == 0 and actual_pc == pc and address == target
                    and permission_fault(arch, mode, syndrome)):
                print(f"PASS synthetic {arch} {mode} at {target:#x}", flush=True)
                continue
        raise SystemExit(f"FAILED SYNTHETIC {arch} {mode}, wanted PC={pc:#x} FAR={target:#x}\n{log}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("arch", choices=["arm64", "x86_64"], nargs="?")
    parser.add_argument("--qemu", help="QEMU executable for the selected architecture")
    parser.add_argument("--clang", default=tool("clang"))
    parser.add_argument("--objcopy", default=tool("llvm-objcopy"))
    options = parser.parse_args()
    if options.qemu and not options.arch:
        parser.error("--qemu requires an architecture")
    output = BUILD / "isolation"
    output.mkdir(parents=True, exist_ok=True)
    for architecture in [options.arch] if options.arch else ("arm64", "x86_64"):
        with tempfile.TemporaryDirectory(dir=output, prefix=architecture + "-") as scratch:
            run(options, architecture, Path(scratch))
