#!/usr/bin/env python3
"""Compare pinned scalar and clock copyout syscalls with stock FreeBSD."""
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


def report(log, cpus, arch, require_fast=False, require_shared=False):
    text = log.read_text(errors="replace").replace("\r", "")
    if f"syscall SMP cpus={cpus}\n" not in text or "syscall SMP probe passed\n" not in text:
        raise ValueError(f"incomplete syscall SMP result in {log}")
    if text.count("clock-burst fork/COW/EFAULT transitions verified") != 1:
        raise ValueError(f"clock-burst transition check did not complete in {log}")
    if arch == "arm64" and text.count("monotonic-burst fork/COW/EFAULT/signal transitions verified") != 1:
        raise ValueError(f"monotonic clock-burst transition check did not complete in {log}")
    case_workers = sum(n for n in (1, 2, 4) if n <= cpus)
    cases = (6 if arch == "arm64" else 4) * case_workers
    partial = text.count("missing-page-partial=1")
    intact = text.count("missing-page-partial=0")
    if partial + intact != cases:
        raise ValueError(f"incomplete missing-page cases in {log}")
    if require_shared and ("file-backed MAP_SHARED verified" not in text or
                           "file-backed MAP_SHARED unavailable" in text or
                           text.count("file-backed MAP_SHARED verified") != cases):
        raise ValueError(f"file-backed MAP_SHARED copyout did not run in {log}")
    if require_fast and partial:
        raise ValueError(f"SwiftBSD modified the first page of a failed copyout in {log}")
    stack_cases = (4 if arch == "arm64" else 2) * case_workers
    if text.count("main-stack fork copyout verified") != stack_cases:
        raise ValueError(f"main-stack fork copyout did not complete in {log}")
    if require_fast and text.count("main-stack MAP_FIXED rejected") != \
            stack_cases:
        raise ValueError(f"main-stack fixed mapping was not rejected in {log}")
    print(f"{log.name}: missing-second-page partial writes={partial}", flush=True)
    rows = re.findall(r"^syscall SMP variant=(direct|indirect|mixed|cred-direct|cred-indirect|res-direct|res-indirect|res-stack-direct|res-stack-indirect|time-direct|time-indirect) workers=(\d+) calls=(\d+) wall-us=(\d+) system-us=(\d+)$",
                      text, re.M)
    variants = ("direct", "indirect", "mixed", "cred-direct", "cred-indirect",
                "res-direct", "res-indirect", "res-stack-direct", "res-stack-indirect")
    if arch == "arm64":
        variants += ("time-direct", "time-indirect")
    expected = [(variant, n) for variant in variants
                for n in (1, 2, 4) if n <= cpus]
    if [(r[0], int(r[1])) for r in rows] != expected:
        raise ValueError(f"incorrect worker counts in {log}")
    for variant, workers, calls, wall, system in rows:
        workers, calls, wall, system = map(int, (workers, calls, wall, system))
        clock_variant = variant.startswith(("res-", "time-"))
        if calls != (12000 if clock_variant else 120000) * workers or wall <= 0:
            raise ValueError(f"invalid calls or time in {log}")
        print(f"{log.name}: {variant} workers={workers} calls={calls} wall={wall/1e6:.3f}s "
              f"throughput={calls*1e6/wall:.0f}/s child-system={system/1e6:.3f}s", flush=True)
    lines = text.splitlines()
    start = lines.index(f"syscall SMP cpus={cpus}")
    end = lines.index("syscall SMP probe passed")
    section = lines[start:end]
    positions = [i for i, line in enumerate(section) if line.startswith("syscall SMP variant=")]
    for position in positions:
        variant = re.search(r"variant=([^ ]+)", section[position]).group(1)
        count = int(re.search(r"workers=(\d+)", section[position]).group(1))
        calls = int(re.search(r"calls=(\d+)", section[position]).group(1))
        interval = re.fullmatch(r"worker intervals mode=(\d+) workers=(\d+) loop-span-us=(\d+) overlap-us=(\d+)",
                                section[position - 1]) if position else None
        if not interval or int(interval[1]) != variants.index(variant) or \
                int(interval[2]) != count or int(interval[3]) < int(interval[4]) or \
                int(interval[3]) <= 0:
            raise ValueError(f"invalid worker overlap interval in {log}")
        if require_fast and variant.startswith(("res-", "time-")) and count >= 4 and int(interval[4]) == 0:
            raise ValueError(f"clock-copyout workers did not overlap in {log}")
        print(f"{log.name}: {variant} workers={count} loop-span={int(interval[3])/1e6:.3f}s "
              f"all-worker-overlap={int(interval[4])/1e6:.3f}s", flush=True)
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
            clock_variant = variant.startswith(("res-", "time-"))
            needs_ap = count > 1 and (not clock_variant or count >= 4)
            if len(values) != cpus or (needs_ap and sum(values[1:]) == 0):
                raise ValueError(f"invalid AP fast-call counts in {log}")
            if require_fast and variant.startswith("res-") and count >= 4 and \
                    max(values[1:]) * 4 < (calls // count) * 3:
                raise ValueError(f"cross-page clock_getres did not repeatedly copy out on APs in {log}")
            if require_fast and variant.startswith("res-stack-") and count >= 4 and \
                    min(values) * 4 < (calls // count) * 3:
                raise ValueError(f"main-stack clock_getres did not repeatedly copy out on every CPU in {log}")
            if require_fast and variant.startswith("time-") and count >= 4 and \
                    min(values) * 4 < (calls // count) * 3:
                raise ValueError(f"monotonic clock_gettime did not repeatedly copy out on every CPU in {log}")
            if require_fast and variant.startswith("res-") and count == 1 and cpus > 1 and \
                    values[0] * 4 < (calls // count) * 3:
                raise ValueError(f"single-worker clock_getres did not batch on CPU0 in {log}")
            if require_fast and variant.startswith("time-") and count == 1 and cpus > 1 and \
                    values[0] * 4 < (calls // count) * 3:
                raise ValueError(f"single-worker clock_gettime did not batch on CPU0 in {log}")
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
    parser.add_argument("--require-file-shared", action="store_true")
    parser.add_argument("--packages-kernel", action="store_true",
                        help="boot the Xfce package kernel with the base probe image")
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
    if args.only != "freebsd" and arm and args.accel == "hvf" and \
            args.kernel is None and not args.packages_kernel:
        parser.error("ARM64 HVF needs a GICv3 kernel; pass --packages-kernel or --kernel *-hvf.elf")
    if args.only != "freebsd" and arm and args.kernel is not None and \
            (args.kernel.stem.endswith("-hvf") != (args.accel == "hvf")):
        parser.error("ARM64 kernel timer profile must match --accel (GICv3 HVF or GICv2 TCG)")
    kernel = args.kernel or build / (("xfce-packages.elf" if arm else "XfcePackages.img")
                                     if args.packages_kernel else ("base.elf" if arm else "Full.img"))
    if arm and args.accel == "hvf" and args.kernel is None:
        kernel = build / "xfce-packages-hvf.elf"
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
                report(log, cpus, cpu, require_shared=True)
        if args.only != "freebsd":
            for cpus in args.cpus:
                log = args.log_dir / f"smp-syscalls-{cpu}-{cpus}-swiftbsd.log"
                argv = top.swift_command(arm, qemu, kernel, image, cpus)
                argv[argv.index("-accel") + 1] = "tcg,thread=multi" if args.accel == "tcg" else "hvf"
                if args.packages_kernel:
                    argv[argv.index("-m") + 1] = "4G"
                    if arm:
                        argv += ["-device", "virtio-rng-device"]
                    else:
                        argv[argv.index("-machine") + 1] = "pc,max-ram-below-4g=3G"
                        for n, option in enumerate(argv):
                            if option.startswith("loader,file="):
                                argv[n] = option.replace("addr=0x40000000", "addr=0x48000000")
                if args.accel == "hvf" and arm:
                    argv[argv.index("-machine") + 1] = "virt,gic-version=3"
                    argv[argv.index("-cpu") + 1] = "host"
                with reference.console(argv, log) as (guest, _, send, until):
                    if args.packages_kernel:
                        until(b"login: ", 90)
                        send("root")
                        until(b"root@swiftbsd:~ # ", 30)
                    else:
                        until(b"RETURN for /bin/sh:")
                        send("")
                        until(b" # ")
                    exercise(send, until)
                    send("/sbin/reboot -pq")
                    if guest.wait(timeout=25):
                        raise RuntimeError(f"SwiftBSD shutdown failed, see {log}")
                report(log, cpus, cpu, args.require_fast,
                       args.require_file_shared or args.packages_kernel)


if __name__ == "__main__":
    try:
        main()
    except (KeyError, ValueError, RuntimeError, OSError, subprocess.SubprocessError) as error:
        sys.exit(str(error))
