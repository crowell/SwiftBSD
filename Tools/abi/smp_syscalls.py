#!/usr/bin/env python3
"""Compare pinned getpid/getppid throughput with stock FreeBSD on 1/2/4 CPUs."""
import argparse
import hashlib
import os
from pathlib import Path
import re
import runpy
import shutil
import subprocess
import sys
import tempfile

import reference
import top


def exercise(send, until, digest=None):
    program = "/usr/bin/smpsys-probe"
    if digest:
        program = "/tmp/smpsys-probe"
        send("tar -xf /dev/vtbd1 -C /tmp smpsys-probe && echo UNPACK-''OK || echo SETUP-''FAILED")
        until(b"UNPACK-OK")
        send(f'test "$(sha256 -q {program})" = {digest} && echo ELF-\'\'OK || echo SETUP-\'\'FAILED')
        until(b"ELF-OK")
    send(f"sysctl kern.smp.cpus kern.clockrate && {program} && echo SMP-''OK || echo SETUP-''FAILED")
    until(b"SMP-OK", 180)


def report(log, cpus, require_fast=False):
    text = log.read_text(errors="replace").replace("\r", "")
    if f"syscall SMP cpus={cpus}\n" not in text or "syscall SMP probe passed\n" not in text:
        raise ValueError(f"incomplete syscall SMP result in {log}")
    rows = re.findall(r"^syscall SMP variant=(direct|indirect|mixed|cred-direct|cred-indirect) workers=(\d+) calls=(\d+) wall-us=(\d+) system-us=(\d+)$",
                      text, re.M)
    expected = [(variant, n) for variant in ("direct", "indirect", "mixed", "cred-direct", "cred-indirect")
                for n in (1, 2, 4) if n <= cpus]
    if [(r[0], int(r[1])) for r in rows] != expected:
        raise ValueError(f"incorrect worker counts in {log}")
    for variant, workers, calls, wall, system in rows:
        workers, calls, wall, system = map(int, (workers, calls, wall, system))
        if calls != 120000 * workers or wall <= 0:
            raise ValueError(f"invalid calls or time in {log}")
        print(f"{log.name}: {variant} workers={workers} calls={calls} wall={wall/1e6:.3f}s "
              f"throughput={calls*1e6/wall:.0f}/s child-system={system/1e6:.3f}s", flush=True)
    lines = text.splitlines()
    start = lines.index(f"syscall SMP cpus={cpus}")
    end = lines.index("syscall SMP probe passed")
    section = lines[start:end]
    positions = [i for i, line in enumerate(section) if line.startswith("syscall SMP variant=")]
    for position in positions:
        count = int(re.search(r"workers=(\d+)", section[position]).group(1))
        ticks = []
        for i in range(cpus + 1):
            match = re.fullmatch(r"ticks (\d+) (\d+) (\d+) (\d+) (\d+) (\d+)", section[position + i + 1])
            if not match or int(match[1]) != i:
                raise ValueError(f"missing per-core states in {log}")
            ticks.append(tuple(map(int, match.groups()[1:])))
        if abs(sum(c[2] for c in ticks[:-1]) - ticks[-1][2]) > cpus * 2:
            raise ValueError(f"aggregate system ticks disagree in {log}")
        print(f"{log.name}: per-core system ticks {[c[2] for c in ticks[:-1]]}", flush=True)
        next_line = position + cpus + 2
        if next_line < len(section) and section[next_line].startswith("fastcalls"):
            values = [int(n) for n in section[next_line].split()[1:]]
            if len(values) != cpus or (count > 1 and sum(values[1:]) == 0):
                raise ValueError(f"invalid AP fast-call counts in {log}")
            print(f"{log.name}: per-core fastcalls {values}", flush=True)
        elif require_fast:
            raise ValueError(f"missing per-core fast-call counts in {log}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--arch", choices=reference.RELEASE, required=True)
    parser.add_argument("--cpus", choices=(1, 2, 4), type=int, nargs="+", default=[1, 2, 4])
    parser.add_argument("--only", choices=("swiftbsd", "freebsd"))
    parser.add_argument("--kernel", type=Path)
    parser.add_argument("--image", type=Path)
    parser.add_argument("--clang", default=".tools/swift/usr/bin/clang")
    parser.add_argument("--fetch", action="store_true")
    parser.add_argument("--require-fast", action="store_true")
    parser.add_argument("--firmware", type=Path, default=os.getenv("QEMU_FIRMWARE"))
    parser.add_argument("--qemu")
    parser.add_argument("--accel", choices=("tcg", "hvf"), default="tcg")
    parser.add_argument("--log-dir", type=Path, default=reference.CACHE)
    args = parser.parse_args()
    cpu = args.arch
    arm = cpu == "arm64"
    qemu = shutil.which(args.qemu or ("qemu-system-aarch64" if arm else "qemu-system-x86_64"))
    if not qemu:
        parser.error("Install the matching QEMU emulator")
    build = reference.BUILD if arm else reference.BUILD / "x86_64"
    kernel = args.kernel or build / ("base.elf" if arm else "Full.img")
    if args.only != "freebsd" and not kernel.is_file():
        parser.error(f"Build {kernel} or pass --kernel")
    args.log_dir.mkdir(exist_ok=True, parents=True)
    reference.CACHE.mkdir(exist_ok=True, parents=True)
    with tempfile.TemporaryDirectory(dir=reference.CACHE) as temp:
        work = Path(temp)
        image = args.image or work / "smpsys.img"
        if not image.is_file():
            build_image = runpy.run_path("Tests/threads.py")["build"]
            build_image(args.clang, build / "base.txz", image, (("smpsys", "Tests/smp-syscalls.c"),))
        program = reference.programs(image, cpu)["smpsys"]
        digest = hashlib.sha256(program).hexdigest()
        if args.only != "swiftbsd":
            disk = reference.media(cpu, args.fetch, work)
            payload = work / "smpsys.tar"
            reference.payload(payload, {"smpsys": program})
            firmware = args.firmware or Path(qemu).resolve().parents[1] / "share/qemu"
            for cpus in args.cpus:
                log = args.log_dir / f"smp-syscalls-{cpu}-{cpus}-freebsd.log"
                accel = "tcg,thread=multi" if args.accel == "tcg" else "hvf"
                argv = reference.command(cpu, qemu, firmware, disk, payload,
                                         accel, memory_mib=2048, cpus=cpus)
                reference.run(cpu, argv, log, volume_mib=8,
                              exercise=lambda send, until: exercise(send, until, digest))
                report(log, cpus)
        if args.only != "freebsd":
            for cpus in args.cpus:
                log = args.log_dir / f"smp-syscalls-{cpu}-{cpus}-swiftbsd.log"
                argv = top.swift_command(arm, qemu, kernel, image, cpus)
                argv[argv.index("-accel") + 1] = "tcg,thread=multi" if args.accel == "tcg" else "hvf"
                if args.accel == "hvf" and arm:
                    argv[argv.index("-machine") + 1] = "virt,gic-version=3"
                    argv[argv.index("-cpu") + 1] = "host"
                with reference.console(argv, log) as (guest, _, send, until):
                    until(b"RETURN for /bin/sh:")
                    send("")
                    until(b" # ")
                    exercise(send, until)
                    send("/sbin/reboot -pq")
                    if guest.wait(timeout=25):
                        raise RuntimeError(f"SwiftBSD shutdown failed, see {log}")
                report(log, cpus, args.require_fast)


if __name__ == "__main__":
    try:
        main()
    except (KeyError, ValueError, RuntimeError, OSError, subprocess.SubprocessError) as error:
        sys.exit(str(error))
