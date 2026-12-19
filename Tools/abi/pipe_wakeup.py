#!/usr/bin/env python3
"""Compare pipe wakeup correctness and idle-waiter retry cost."""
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
    program = "/usr/bin/pipewake-probe"
    if digest:
        program = "/tmp/pipewake-probe"
        send("tar -xf /dev/vtbd1 -C /tmp pipewake-probe && echo UNPACK-''OK || echo SETUP-''FAILED")
        until(b"UNPACK-OK")
        send(f'test "$(sha256 -q {program})" = {digest} && echo ELF-\'\'OK || echo SETUP-\'\'FAILED')
        until(b"ELF-OK")
    send(f"{program} && echo PIPE-''OK || echo SETUP-''FAILED")
    until(b"PIPE-OK", 180)


def report(log):
    output = log.read_text(errors="replace").replace("\r", "")
    match = re.search(r"^pipe wake rounds=(\d+) idle=(\d+) wall-us=(\d+) idle-vcsw=(\d+)$", output, re.M)
    if not match or "pipe wake probe passed\n" not in output:
        raise ValueError(f"incomplete pipe wake result in {log}")
    rounds, idle, wall, switches = map(int, match.groups())
    if rounds != 3000 or idle != 2 or wall <= 0 or switches < idle:
        raise ValueError(f"invalid pipe wake result in {log}")
    print(f"{log.name}: rounds={rounds} wall={wall/1e6:.3f}s "
          f"roundtrips={rounds*1e6/wall:.0f}/s idle-voluntary-switches={switches}", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--arch", choices=reference.RELEASE, required=True)
    parser.add_argument("--cpus", choices=(1, 2, 4), type=int, nargs="+", default=[1, 4])
    parser.add_argument("--only", choices=("swiftbsd", "freebsd"))
    parser.add_argument("--kernel", type=Path)
    parser.add_argument("--image", type=Path)
    parser.add_argument("--clang", default=".tools/swift/usr/bin/clang")
    parser.add_argument("--qemu")
    parser.add_argument("--fetch", action="store_true")
    parser.add_argument("--accel", choices=("tcg", "hvf"), default="tcg")
    parser.add_argument("--firmware", type=Path, default=os.getenv("QEMU_FIRMWARE"))
    parser.add_argument("--log-dir", type=Path, default=reference.CACHE)
    args = parser.parse_args()
    arm = args.arch == "arm64"
    qemu = shutil.which(args.qemu or ("qemu-system-aarch64" if arm else "qemu-system-x86_64"))
    if not qemu:
        parser.error("Install the matching QEMU emulator")
    build = reference.BUILD if arm else reference.BUILD / "x86_64"
    arm_kernel = "base-hvf.elf" if args.accel == "hvf" else "base.elf"
    kernel = args.kernel or build / (arm_kernel if arm else "Full.img")
    if args.only != "freebsd" and not kernel.is_file():
        parser.error(f"Build {kernel} or pass --kernel")
    args.log_dir.mkdir(exist_ok=True, parents=True)
    reference.CACHE.mkdir(exist_ok=True, parents=True)
    with tempfile.TemporaryDirectory(dir=reference.CACHE) as temp:
        work = Path(temp)
        image = args.image or work / "pipewake.img"
        if not image.is_file():
            build_image = runpy.run_path("Tests/threads.py")["build"]
            build_image(args.clang, build / "base.txz", image,
                        (("pipewake", "Tests/pipe-wakeup.c"),))
        program = reference.programs(image, args.arch)["pipewake"]
        digest = hashlib.sha256(program).hexdigest()
        firmware = args.firmware or Path(qemu).resolve().parents[1] / "share/qemu"
        if args.only != "swiftbsd":
            disk = reference.media(args.arch, args.fetch, work)
            payload = work / "pipewake.tar"
            reference.payload(payload, {"pipewake": program})
            for cpus in args.cpus:
                log = args.log_dir / f"pipe-wake-{args.arch}-{cpus}-freebsd.log"
                accel = "tcg,thread=multi" if args.accel == "tcg" else "hvf"
                argv = reference.command(args.arch, qemu, firmware, disk, payload,
                                         accel, memory_mib=2048, cpus=cpus)
                if not arm:
                    argv[argv.index("-cpu") + 1] = "max,-avx,-fsgsbase"
                reference.run(args.arch, argv, log, volume_mib=8,
                              exercise=lambda send, until: exercise(send, until, digest))
                report(log)
        if args.only != "freebsd":
            for cpus in args.cpus:
                log = args.log_dir / f"pipe-wake-{args.arch}-{cpus}-swiftbsd.log"
                argv = top.swift_command(arm, qemu, kernel, image, cpus)
                argv[argv.index("-accel") + 1] = "tcg,thread=multi" if args.accel == "tcg" else "hvf"
                if args.accel == "hvf" and arm:
                    argv[argv.index("-machine") + 1] = "virt,gic-version=3"
                    argv[argv.index("-cpu") + 1] = "host"
                    argv += ["-device", "virtio-rng-device"]
                with reference.console(argv, log) as (guest, _, send, until):
                    until(b"RETURN for /bin/sh:")
                    send("")
                    until(b" # ")
                    exercise(send, until)
                    send("/sbin/reboot -pq")
                    if guest.wait(timeout=25):
                        raise RuntimeError(f"SwiftBSD shutdown failed, see {log}")
                report(log)


if __name__ == "__main__":
    try:
        main()
    except (KeyError, ValueError, RuntimeError, OSError, subprocess.SubprocessError) as error:
        sys.exit(str(error))
