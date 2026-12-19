#!/usr/bin/env python3
"""Run the stock-libthr SMP probe against a package kernel in a private QEMU guest."""
import argparse
from pathlib import Path
import re
import shutil
import sys

import reference
import top


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--arch", choices=("arm64", "amd64"), required=True)
    parser.add_argument("--accel", choices=("hvf", "tcg"), required=True)
    parser.add_argument("--cpus", choices=(1, 2, 4), type=int, nargs="+", default=[1, 2, 4])
    parser.add_argument("--kernel", type=Path, required=True)
    parser.add_argument("--image", type=Path, required=True)
    parser.add_argument("--qemu")
    parser.add_argument("--log-dir", type=Path, default=reference.CACHE)
    args = parser.parse_args()
    arm = args.arch == "arm64"
    if args.accel == "hvf" and not arm:
        parser.error("amd64 HVF requires an amd64 host")
    qemu = shutil.which(args.qemu or ("qemu-system-aarch64" if arm else "qemu-system-x86_64"))
    if not qemu or not args.kernel.is_file() or not args.image.is_file():
        parser.error("QEMU, package kernel and probe image must exist")
    if "smp" not in reference.programs(args.image, args.arch):
        parser.error("probe image lacks /usr/bin/smp-probe")
    args.log_dir.mkdir(parents=True, exist_ok=True)
    for cpus in args.cpus:
        log = args.log_dir / f"smp-pkg-threads-{args.arch}-{cpus}.log"
        argv = top.swift_command(arm, qemu, args.kernel, args.image, cpus)
        argv[argv.index("-accel") + 1] = "hvf" if args.accel == "hvf" else "tcg,thread=multi"
        argv[argv.index("-m") + 1] = "4G"
        if arm:
            argv[argv.index("-machine") + 1] = "virt,gic-version=3"
            argv[argv.index("-cpu") + 1] = "host" if args.accel == "hvf" else "max"
            argv += ["-device", "virtio-rng-device"]
        else:
            argv[argv.index("-machine") + 1] = "pc,max-ram-below-4g=3G"
            for n, option in enumerate(argv):
                if option.startswith("loader,file="):
                    argv[n] = option.replace("addr=0x40000000", "addr=0x48000000")
        with reference.console(argv, log) as (guest, _, send, until):
            until(b"login: ", 90)
            send("root")
            until(b"root@swiftbsd:~ # ", 30)
            send("/usr/bin/smp-probe && echo THREAD-''OK || echo SETUP-''FAILED")
            until(b"THREAD-OK", 120)
            send("/sbin/reboot -pq")
            if guest.wait(timeout=25):
                raise RuntimeError(f"SwiftBSD shutdown failed, see {log}")
        data = log.read_text(errors="replace")
        available = re.search(r"smp available=(\d+)", data)
        elapsed = re.search(r"smp elapsed-us=(\d+)", data)
        if not available or int(available[1]) != cpus or not elapsed or "smp probe passed" not in data:
            raise RuntimeError(f"Incomplete thread probe, see {log}")
        print(f"{args.arch} {cpus} vCPU threads elapsed={int(elapsed[1]) / 1000:.1f}ms passed", flush=True)


if __name__ == "__main__":
    try:
        main()
    except (KeyError, ValueError, RuntimeError, OSError) as error:
        sys.exit(str(error))
