#!/usr/bin/env python3
"""Run the SMP probe from make check-smp on FreeBSD 15.2 GENERIC."""
import argparse
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile

import reference


def elapsed(data, cpus):
    # A guest that silently fell back to one CPU can pass all single-CPU
    # checks. Require exactly one result for the requested CPU count.
    if re.findall(rb"^smp available=(\d+)$", data, re.M) != [str(cpus).encode()]:
        raise RuntimeError(f"Expected the SMP probe to see {cpus} CPUs")
    times = re.findall(rb"^smp elapsed-us=(\d+)$", data, re.M)
    if len(times) != 1 or not int(times[0]):
        raise RuntimeError("Expected one positive SMP elapsed time")
    return int(times[0])


def timings(data, cpus):
    # Require the same set of positive measurements on every guest.
    files = re.findall(rb"^smp file loop cpu=(\d+) rounds=64 mean-ns=(\d+)$", data, re.M)
    expected = [0] if cpus == 1 else [0, cpus - 1]
    if [int(cpu) for cpu, _ in files] != expected or any(int(t) == 0 for _, t in files):
        raise RuntimeError("Missing or invalid GENERIC file timing")
    pipe = re.findall(rb"^smp pipe roundtrip rounds=128 mean-ns=(\d+)$", data, re.M)
    if len(pipe) != 1 or not int(pipe[0]) or b"smp pipe roundtrip passed" not in data.splitlines():
        raise RuntimeError("Missing or invalid GENERIC pipe timing")
    if b"smp shared offset passed" not in data.splitlines():
        raise RuntimeError("Incomplete GENERIC shared offset probe")
    parallel = {}
    for kind in ("mutable", "rings"):
        prefix = f"smp {kind} workers={cpus} rounds=128 elapsed-us=".encode()
        matches = re.findall(rb"^" + prefix + rb"(\d+)$", data, re.M)
        if len(matches) != 1 or not int(matches[0]):
            raise RuntimeError(f"Missing or invalid GENERIC {kind} timing")
        parallel[kind] = int(matches[0])
    return [(int(cpu), int(t)) for cpu, t in files], int(pipe[0]), parallel


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--arch", required=True, choices=reference.RELEASE)
    parser.add_argument("--cpus", type=int, choices=range(1, 5), default=4)
    parser.add_argument("--tmpfs", action="store_true",
                        help="mount tmpfs on /tmp instead of the default UFS memory disk")
    parser.add_argument("--image", type=Path, help="override the architecture's smp.img")
    parser.add_argument("--fetch", action="store_true", help="allow verified mini-memstick download")
    parser.add_argument("--firmware", type=Path, default=os.getenv("QEMU_FIRMWARE"))
    parser.add_argument("--qemu")
    parser.add_argument("--accel", choices=("auto", "hvf", "tcg"), default="auto")
    args = parser.parse_args()
    arm = args.arch == "arm64"
    qemu = shutil.which(args.qemu or ("qemu-system-aarch64" if arm else "qemu-system-x86_64"))
    if not qemu:
        parser.error("Install the matching QEMU emulator")
    firmware = args.firmware or Path(qemu).resolve().parents[1] / "share/qemu"
    image = args.image or (reference.BUILD if arm else reference.BUILD / "x86_64") / "smp.img"
    if not image.is_file():
        parser.error(f"Missing {image}. Run make check-smp or pass --image.")
    probes = reference.select_probes(args.arch, [image], ["smp", "pthread"])
    reference.CACHE.mkdir(exist_ok=True, parents=True)
    with tempfile.TemporaryDirectory(dir=reference.CACHE) as temp:
        work = Path(temp)
        disk = reference.media(args.arch, args.fetch, work)
        path = work / "smp.tar"
        reference.payload(path, probes)
        argv = reference.command(args.arch, qemu, firmware, disk, path, args.accel,
                                 memory_mib=2048, cpus=args.cpus)
        if not arm:
            argv[argv.index("-cpu") + 1] = "max,-avx,-fsgsbase"
        suffix = "-tmpfs" if args.tmpfs else ""
        log = reference.CACHE / f"smp-{args.arch}-{args.cpus}{suffix}.log"
        print(f"Booting FreeBSD {args.arch} with {args.cpus} CPUs, log {log}", flush=True)
        data = reference.run(args.arch, argv, log, tmpfs=args.tmpfs)
        if not reference.results(args.arch, data, probes):
            return 1
        for cpu in range(args.cpus):
            if f"smp file dispatch cpu={cpu} counters=0".encode() not in data.splitlines():
                raise RuntimeError(f"Missing GENERIC file dispatch result on CPU {cpu}")
        if b"smp file dispatch passed" not in data.splitlines():
            raise RuntimeError("Incomplete file dispatch probe")
        if f"smp pipe dispatch cpu={args.cpus-1} counters=0 passed".encode() not in data.splitlines():
            raise RuntimeError("Incomplete GENERIC pipe dispatch probe")
        files, pipe, parallel = timings(data, args.cpus)
        for cpu, ns in files:
            print(f"smp file loop cpu={cpu} rounds=64 mean-ns={ns}")
        print(f"smp pipe roundtrip rounds=128 mean-ns={pipe}")
        for kind, duration in parallel.items():
            print(f"smp {kind} workers={args.cpus} rounds=128 elapsed-us={duration}")
        print(f"{args.arch} cpus={args.cpus} smp elapsed-us={elapsed(data, args.cpus)}")
        return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (ValueError, RuntimeError, OSError, subprocess.SubprocessError) as error:
        sys.exit(str(error))
