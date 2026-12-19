#!/usr/bin/env python3
"""Exercise VM counters and fork under memory pressure on isolated single-user guests."""
import argparse
import hashlib
import os
from pathlib import Path
import runpy
import shutil
import subprocess
import sys
import tempfile

import reference
import top


def exercise(send, until, stock_digest=None):
    program = "/usr/bin/credit-probe"
    if stock_digest:
        program = "/tmp/credit-probe"
        send("tar -xf /dev/vtbd1 -C /tmp credit-probe && echo UNPACK-''OK || echo SETUP-''FAILED")
        until(b"UNPACK-OK")
        send(f'test "$(sha256 -q {program})" = {stock_digest} && echo ELF-\'\'OK || echo SETUP-\'\'FAILED')
        until(b"ELF-OK")
    send(f"sysctl vm.vmtotal && {program} && echo VM-''OK || echo SETUP-''FAILED")
    until(b"VM-OK", 60)


def report(log):
    text = log.read_bytes().replace(b"\r", b"").decode("utf-8", "replace")
    lines = text.splitlines()
    required = ("Processes:\t", "start vm=", "events syscalls=", "events busy loop interrupts=")
    if "VM pressure passed" not in lines or any(
            not any(line.startswith(prefix) for line in lines) for prefix in required):
        raise ValueError(f"incomplete vm.vmtotal or probe output in {log}")
    for stage in ("untouched", "touched", "MADV_FREE"):
        if not any(line.startswith(f"mmap delta={32 << 20} {stage} vm=") for line in lines):
            raise ValueError(f"missing {stage} measurement in {log}")
    print(log, flush=True)
    for line in lines:
        if line.startswith(("start vm=", "mmap delta=", "children=", "reaped vm=", "events ")):
            print(line)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--arch", choices=reference.RELEASE, required=True)
    parser.add_argument("--only", choices=("swiftbsd", "freebsd"))
    parser.add_argument("--kernel", type=Path)
    parser.add_argument("--image", type=Path, help="reuse a test volume containing /usr/bin/credit-probe")
    parser.add_argument("--clang", default=".tools/swift/usr/bin/clang")
    parser.add_argument("--fetch", action="store_true", help="allow verified mini-memstick download")
    parser.add_argument("--firmware", type=Path, default=os.getenv("QEMU_FIRMWARE"))
    parser.add_argument("--qemu")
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
        image = args.image or work / "pressure.img"
        if not args.image:
            build_image = runpy.run_path("Tests/threads.py")["build"]
            build_image(args.clang, build / "base.txz", image, (("credit", "Tests/vm-pressure.c"),))
        program = reference.programs(image, cpu)["credit"]
        digest = hashlib.sha256(program).hexdigest()
        print(f"{cpu} VM pressure probe SHA256 {digest}", flush=True)
        if args.only != "swiftbsd":
            log = args.log_dir / f"vm-pressure-{cpu}-freebsd.log"
            disk = reference.media(cpu, args.fetch, work)
            payload = work / "pressure.tar"
            reference.payload(payload, {"credit": program})
            firmware = args.firmware or Path(qemu).resolve().parents[1] / "share/qemu"
            # Allow for firmware and GENERIC to approach the single-user
            # SwiftBSD profile's 256 MiB of managed frames.
            argv = reference.command(cpu, qemu, firmware, disk, payload, "tcg", memory_mib=304)
            reference.run(cpu, argv, log, volume_mib=8,
                          exercise=lambda send, until: exercise(send, until, digest))
            report(log)
        if args.only != "freebsd":
            log = args.log_dir / f"vm-pressure-{cpu}-swiftbsd.log"
            argv = top.swift_command(arm, qemu, kernel, image, 1)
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
