#!/usr/bin/env python3
"""Run fstat ABI and SMP probes against SwiftBSD and stock FreeBSD."""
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
    program = "/usr/bin/smpfstat-probe"
    if digest:
        program = "/tmp/smpfstat-probe"
        send("tar -xf /dev/vtbd1 -C /tmp smpfstat-probe && echo UNPACK-''OK || echo SETUP-''FAILED")
        until(b"UNPACK-OK")
        send(f'test "$(sha256 -q {program})" = {digest} && echo ELF-\'\'OK || echo SETUP-\'\'FAILED')
        until(b"ELF-OK")
    send(f"{program} && echo FSTAT-''OK || echo SETUP-''FAILED")
    until(b"FSTAT-OK", 180)


def report(log, cpus, swift, require_fast=True):
    output = log.read_text(errors="replace").replace("\r", "")
    if (f"fstat SMP cpus={cpus}\n" not in output or
            "fstat edges: exact ABI/EFAULT/Capsicum/fd reuse/exec verified\n" not in output or
            "fstat mutable metadata path=" not in output or
            "fstat SMP probe passed\n" not in output):
        raise ValueError(f"incomplete fstat probe in {log}")
    section = output.split(f"fstat SMP cpus={cpus}\n", 1)[1].split("fstat SMP probe passed", 1)[0]
    rows = re.findall(r"^fstat mode=(direct|indirect) workers=(\d+) calls=(\d+) "
                      r"wall-us=(\d+) overlap-us=(\d+)\n"
                      r"fastcalls((?: \d+)+)$", section, re.M)
    expected = [(mode, cpus) for mode in ("direct", "indirect")]
    if swift and [(row[0], int(row[1])) for row in rows] != expected:
        raise ValueError(f"incorrect fstat worker matrix in {log}")
    if not swift:
        rows = re.findall(r"^fstat mode=(direct|indirect) workers=(\d+) calls=(\d+) "
                          r"wall-us=(\d+) overlap-us=(\d+)$", section, re.M)
        if [(row[0], int(row[1])) for row in rows] != expected:
            raise ValueError(f"incorrect FreeBSD fstat worker matrix in {log}")
    for row in rows:
        mode, workers, calls, wall, overlap = row[:5]
        workers, calls, wall, overlap = map(int, (workers, calls, wall, overlap))
        if calls != 20000 * workers or wall <= 0 or overlap > wall or \
                (workers > 1 and overlap == 0):
            raise ValueError(f"invalid fstat measurement in {log}")
        fast = list(map(int, row[5].split())) if swift else []
        if swift and (len(fast) != cpus or
                      (require_fast and cpus > 1 and any(n < 10000 for n in fast[1:]))):
            raise ValueError(f"fstat did not run enough calls on APs in {log}")
        print(f"{log.name}: {mode} workers={workers} wall={wall/1e6:.3f}s "
              f"overlap={overlap/1e6:.3f}s fast={fast}", flush=True)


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
                        help="record a prior SwiftBSD kernel without the AP fstat fast path")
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
        image = args.image or work / "smpfstat.img"
        if not image.is_file():
            build_image = runpy.run_path("Tests/threads.py")["build"]
            build_image(args.clang, build / "base.txz", image,
                        (("smpfstat", "Tests/smp-fstat.c"),))
        program = reference.programs(image, args.arch)["smpfstat"]
        digest = hashlib.sha256(program).hexdigest()
        print(f"{args.arch} fstat probe SHA256 {digest}", flush=True)
        if args.only != "swiftbsd":
            disk = reference.media(args.arch, args.fetch, work)
            payload = work / "smpfstat.tar"
            reference.payload(payload, {"smpfstat": program})
            firmware = args.firmware or Path(qemu).resolve().parents[1] / "share/qemu"
            for cpus in args.cpus:
                log = args.log_dir / f"smp-fstat-{args.arch}-{cpus}-freebsd.log"
                accelerator = "hvf" if args.accel == "hvf" else "tcg,thread=multi"
                argv = reference.command(args.arch, qemu, firmware, disk, payload,
                                         accelerator, cpus=cpus)
                reference.run(args.arch, argv, log, volume_mib=8,
                              exercise=lambda send, until: exercise(send, until, digest))
                report(log, cpus, False)
        if args.only != "freebsd":
            for cpus in args.cpus:
                log = args.log_dir / f"smp-fstat-{args.arch}-{cpus}-swiftbsd.log"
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
