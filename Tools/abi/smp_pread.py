#!/usr/bin/env python3
"""Run immutable-base pread ABI and SMP probes against SwiftBSD and FreeBSD."""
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
    program = "/usr/bin/smppread-probe"
    if digest:
        program = "/tmp/smppread-probe"
        send("tar -xf /dev/vtbd1 -C /tmp smppread-probe && echo UNPACK-''OK || echo SETUP-''FAILED")
        until(b"UNPACK-OK")
        send(f'test "$(sha256 -q {program})" = {digest} && echo ELF-\'\'OK || echo SETUP-\'\'FAILED')
        until(b"ELF-OK")
    send(f"{program} && echo PREAD-''OK || echo SETUP-''FAILED")
    until(b"PREAD-OK", 180)


def report(log, cpus, swift, require_fast=True):
    output = log.read_text(errors="replace").replace("\r", "")
    if (f"pread SMP cpus={cpus}\n" not in output or
            "pread edges: offset/EOF/EFAULT/Capsicum/fd reuse verified\n" not in output or
            "pread SMP probe passed\n" not in output):
        raise ValueError(f"incomplete pread probe in {log}")
    section = output.split(f"pread SMP cpus={cpus}\n", 1)[1].split("pread SMP probe passed", 1)[0]
    rows = re.findall(r"^pread variant=(direct|indirect) workers=(\d+) calls=(\d+) "
                      r"wall-us=(\d+) system-us=(\d+) loop-span-us=(\d+) overlap-us=(\d+)\n"
                      r"fastcalls((?: \d+)+)\n"
                      r"system-ticks((?: \d+)+)$", section, re.M)
    expected = [(variant, count) for count in (1, 2, 4) if count <= cpus
                for variant in ("direct", "indirect")]
    if [(row[0], int(row[1])) for row in rows] != expected:
        raise ValueError(f"incorrect pread worker matrix in {log}")
    for variant, workers, calls, wall, system, span, overlap, fast, ticks in rows:
        workers, calls, wall, system, span, overlap = map(
            int, (workers, calls, wall, system, span, overlap))
        fast = list(map(int, fast.split()))
        ticks = list(map(int, ticks.split()))
        if (calls != 30000 * workers or min(wall, span) <= 0 or
                len(fast) != cpus or len(ticks) != cpus or
                (workers > 1 and overlap == 0)):
            raise ValueError(f"invalid or serialized pread measurement in {log}")
        if swift and require_fast and cpus > 1 and workers == cpus and sum(fast[1:]) < calls // 4:
            raise ValueError(f"pread did not run enough calls on APs in {log}")
        print(f"{log.name}: {variant} workers={workers} wall={wall/1e6:.3f}s "
              f"system/wall={system/wall:.2f} overlap={overlap/1e6:.3f}s "
              f"fast={fast} system_ticks={ticks}", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--arch", choices=reference.RELEASE, required=True)
    parser.add_argument("--cpus", choices=(1, 2, 4), type=int, nargs="+", default=[1, 2, 4])
    parser.add_argument("--only", choices=("swiftbsd", "freebsd"))
    parser.add_argument("--kernel", type=Path)
    parser.add_argument("--image", type=Path)
    parser.add_argument("--clang", default=".tools/swift/usr/bin/clang")
    parser.add_argument("--fetch", action="store_true")
    parser.add_argument("--firmware", type=Path, default=os.getenv("QEMU_FIRMWARE"))
    parser.add_argument("--qemu")
    parser.add_argument("--accel", choices=("tcg", "hvf"), default="tcg")
    parser.add_argument("--packages-kernel", action="store_true",
                        help="boot the full package/Xfce profile with the probe base image")
    parser.add_argument("--allow-serial-baseline", action="store_true",
                        help="record a prior SwiftBSD kernel without the AP pread fast path")
    parser.add_argument("--log-dir", type=Path, default=reference.CACHE)
    args = parser.parse_args()
    arm = args.arch == "arm64"
    if args.accel == "hvf" and not arm:
        parser.error("amd64 HVF needs an amd64 host")
    qemu = shutil.which(args.qemu or ("qemu-system-aarch64" if arm else "qemu-system-x86_64"))
    if not qemu:
        parser.error("Install the matching QEMU emulator")
    build = reference.BUILD if arm else reference.BUILD / "x86_64"
    kernel = args.kernel or build / (("xfce-packages-hvf.elf" if args.accel == "hvf" else
                                      "xfce-packages.elf") if arm and args.packages_kernel else
                                     "XfcePackages.img" if args.packages_kernel else
                                     "base.elf" if arm else "Full.img")
    if args.only != "freebsd" and not kernel.is_file():
        parser.error(f"Build {kernel} or pass --kernel")
    args.log_dir.mkdir(exist_ok=True, parents=True)
    reference.CACHE.mkdir(exist_ok=True, parents=True)
    with tempfile.TemporaryDirectory(dir=reference.CACHE) as temp:
        work = Path(temp)
        image = args.image or work / "smppread.img"
        if not image.is_file():
            build_image = runpy.run_path("Tests/threads.py")["build"]
            build_image(args.clang, build / "base.txz", image,
                        (("smppread", "Tests/smp-pread.c"),))
        program = reference.programs(image, args.arch)["smppread"]
        digest = hashlib.sha256(program).hexdigest()
        print(f"{args.arch} pread probe SHA256 {digest}", flush=True)
        if args.only != "swiftbsd":
            disk = reference.media(args.arch, args.fetch, work)
            payload = work / "smppread.tar"
            reference.payload(payload, {"smppread": program})
            firmware = args.firmware or Path(qemu).resolve().parents[1] / "share/qemu"
            for cpus in args.cpus:
                log = args.log_dir / f"smp-pread-{args.arch}-{cpus}-freebsd.log"
                accelerator = "hvf" if args.accel == "hvf" else "tcg,thread=multi"
                argv = reference.command(args.arch, qemu, firmware, disk, payload,
                                         accelerator, cpus=cpus)
                reference.run(args.arch, argv, log, volume_mib=8,
                              exercise=lambda send, until: exercise(send, until, digest))
                report(log, cpus, False)
        if args.only != "freebsd":
            for cpus in args.cpus:
                log = args.log_dir / f"smp-pread-{args.arch}-{cpus}-swiftbsd.log"
                argv = top.swift_command(arm, qemu, kernel, image, cpus)
                argv[argv.index("-accel") + 1] = "hvf" if args.accel == "hvf" else "tcg,thread=multi"
                if args.packages_kernel:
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
                report(log, cpus, True, not args.allow_serial_baseline)


if __name__ == "__main__":
    try:
        main()
    except (KeyError, ValueError, RuntimeError, OSError, subprocess.SubprocessError) as error:
        sys.exit(str(error))
