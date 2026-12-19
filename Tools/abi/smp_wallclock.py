#!/usr/bin/env python3
"""Compare realtime syscall execution with stock FreeBSD on both CPUs."""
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
    program = "/usr/bin/wallclock-probe"
    if digest:
        program = "/tmp/wallclock-probe"
        send("tar -xf /dev/vtbd1 -C /tmp wallclock-probe && echo UNPACK-''OK || echo SETUP-''FAILED")
        until(b"UNPACK-OK")
        send(f'test "$(sha256 -q {program})" = {digest} && echo ELF-\'\'OK || echo SETUP-\'\'FAILED')
        until(b"ELF-OK")
    send(f"{program} && echo WALLCLOCK-''OK || echo SETUP-''FAILED")
    until(b"WALLCLOCK-OK", 180)


def report(log, cpus, swiftbsd, require_fast=False):
    data = log.read_text(errors="replace").replace("\r", "")
    if data.count("wallclock SMP probe passed") != 1:
        raise ValueError(f"incomplete wallclock probe in {log}")
    rows = re.findall(r"^wallclock mode=(gettimeofday-raw|gettimeofday-unpinned|realtime-raw|realtime-unpinned|second-raw|gettimeofday-libc) "
                      r"workers=(\d+) calls=(\d+) wall-us=(\d+) overlap-us=(\d+)$", data, re.M)
    variants = ("gettimeofday-raw", "realtime-raw", "second-raw", "gettimeofday-libc")
    if cpus > 1:
        variants += ("gettimeofday-unpinned", "realtime-unpinned")
    if [(mode, int(workers)) for mode, workers, *_ in rows] != [(mode, cpus) for mode in variants]:
        raise ValueError(f"missing wallclock syscall result in {log}")
    timings = {}
    for mode, workers, calls, wall, overlap in rows:
        calls, wall, overlap = map(int, (calls, wall, overlap))
        if calls != 20000 * cpus or wall <= 0 or overlap > wall or (cpus > 1 and overlap == 0):
            raise ValueError(f"invalid throughput in {log}")
        timings[mode] = wall
        print(f"{log.name}: {mode} {cpus} CPUs {calls} calls in {wall/1e6:.3f}s "
              f"({calls*1e6/wall:.0f}/s), overlap {overlap/1e6:.3f}s",
              flush=True)
    if swiftbsd and require_fast and cpus == 1:
        # The serial realtime dispatcher must not regress to the costly
        # process CPU-clock path. Compare calls in the same guest run to
        # avoid an absolute threshold tied to host acceleration.
        limit = timings["gettimeofday-raw"] * 4
        if timings["realtime-raw"] > limit or timings["second-raw"] > limit:
            raise ValueError(f"serial realtime clock dispatch regressed in {log}")
    fast = re.findall(r"^fastcalls((?: \d+)+)$", data, re.M)
    if swiftbsd:
        if len(fast) != len(variants):
            raise ValueError(f"missing per-CPU fastcall counts in {log}")
        for mode, row in zip(variants, fast):
            values = [int(item) for item in row.split()]
            minimum = 1000 if mode.endswith("unpinned") else 18000
            if len(values) != cpus or (require_fast and cpus > 1 and mode != "gettimeofday-libc" and
                                      any(n <= minimum for n in values[1:])):
                raise ValueError(f"{mode} did not execute on each AP in {log}")
            print(f"{log.name}: {mode} per-CPU fastcalls {values}", flush=True)
    elif fast:
        raise ValueError(f"stock FreeBSD unexpectedly advertised SwiftBSD counters in {log}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--arch", choices=reference.RELEASE, required=True)
    parser.add_argument("--cpus", choices=(1, 4), type=int, nargs="+", default=[1, 4])
    parser.add_argument("--only", choices=("swiftbsd", "freebsd"))
    parser.add_argument("--require-fast", action="store_true")
    parser.add_argument("--kernel", type=Path)
    parser.add_argument("--image", type=Path)
    parser.add_argument("--clang", default=".tools/swift/usr/bin/clang")
    parser.add_argument("--fetch", action="store_true")
    parser.add_argument("--firmware", type=Path, default=os.getenv("QEMU_FIRMWARE"))
    parser.add_argument("--qemu")
    parser.add_argument("--accel", choices=("tcg", "hvf"), default="tcg")
    parser.add_argument("--log-dir", type=Path, default=reference.CACHE)
    args = parser.parse_args()
    arm = args.arch == "arm64"
    if not arm and args.accel == "hvf":
        parser.error("amd64 HVF needs an amd64 host")
    qemu = shutil.which(args.qemu or ("qemu-system-aarch64" if arm else "qemu-system-x86_64"))
    if not qemu:
        parser.error("Install the matching QEMU emulator")
    build = reference.BUILD if arm else reference.BUILD / "x86_64"
    kernel = args.kernel or build / ("xfce-packages-hvf.elf" if arm and args.accel == "hvf" else
                                     "xfce-packages.elf" if arm else "XfcePackages.img")
    if args.only != "freebsd" and (not kernel.is_file() or
                                    (arm and args.accel == "hvf" and not kernel.stem.endswith("-hvf"))):
        parser.error("Build a package kernel matching the requested architecture/accelerator")
    args.log_dir.mkdir(exist_ok=True, parents=True)
    reference.CACHE.mkdir(exist_ok=True, parents=True)
    with tempfile.TemporaryDirectory(dir=reference.CACHE) as temp:
        work = Path(temp)
        image = args.image or work / "wallclock.img"
        if not image.is_file():
            build_image = runpy.run_path("Tests/threads.py")["build"]
            build_image(args.clang, build / "base.txz", image,
                        (("wallclock", "Tests/smp-wallclock.c"),))
        program = reference.programs(image, args.arch)["wallclock"]
        digest = hashlib.sha256(program).hexdigest()
        if args.only != "swiftbsd":
            disk = reference.media(args.arch, args.fetch, work)
            payload = work / "wallclock.tar"
            reference.payload(payload, {"wallclock": program})
            firmware = args.firmware or Path(qemu).resolve().parents[1] / "share/qemu"
            for cpus in args.cpus:
                log = args.log_dir / f"smp-wallclock-{args.arch}-{cpus}-freebsd.log"
                accel = "tcg,thread=multi" if args.accel == "tcg" else "hvf"
                argv = reference.command(args.arch, qemu, firmware, disk, payload,
                                         accel, memory_mib=4096, cpus=cpus)
                reference.run(args.arch, argv, log, volume_mib=8,
                              exercise=lambda send, until: exercise(send, until, digest))
                report(log, cpus, False)
        if args.only != "freebsd":
            for cpus in args.cpus:
                log = args.log_dir / f"smp-wallclock-{args.arch}-{cpus}-swiftbsd.log"
                argv = top.swift_command(arm, qemu, kernel, image, cpus)
                argv[argv.index("-accel") + 1] = "tcg,thread=multi" if args.accel == "tcg" else "hvf"
                argv[argv.index("-m") + 1] = "4G"
                if arm:
                    argv += ["-device", "virtio-rng-device"]
                else:
                    argv[argv.index("-machine") + 1] = "pc,max-ram-below-4g=3G"
                    for n, option in enumerate(argv):
                        if option.startswith("loader,file="):
                            argv[n] = option.replace("addr=0x40000000", "addr=0x48000000")
                if arm and args.accel == "hvf":
                    argv[argv.index("-machine") + 1] = "virt,gic-version=3"
                    argv[argv.index("-cpu") + 1] = "host"
                with reference.console(argv, log) as (guest, _, send, until):
                    until(b"login: ", 90)
                    send("root")
                    until(b"root@swiftbsd:~ # ", 30)
                    exercise(send, until)
                    send("/sbin/reboot -pq")
                    if guest.wait(timeout=25):
                        raise RuntimeError(f"SwiftBSD shutdown failed, see {log}")
                report(log, cpus, True, args.require_fast)


if __name__ == "__main__":
    try:
        main()
    except (KeyError, ValueError, RuntimeError, OSError, subprocess.SubprocessError) as error:
        sys.exit(str(error))
