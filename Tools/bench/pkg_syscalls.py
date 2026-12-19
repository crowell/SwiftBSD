#!/usr/bin/env python3
"""Measure concurrent small-file syscalls on a disposable package disk.

Run after staging the Xfce package image and building a package kernel::

    python3 Tools/bench/pkg_syscalls.py --arch arm64 --accel hvf \
      --kernel .build/xfce-packages-hvf.elf --cpus 4 --workers 4 --files 2000

Each run creates a fresh sparse v7 disk, boots stock FreeBSD userland, and
reports wall time, syscall count and real per-core statclock deltas. No
existing guest disk is opened for writing. Repeat with 1, 2 and 4 CPUs and
with baseline and candidate kernels on the same host.
"""
import argparse
import json
import re
import subprocess
import sys
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.dont_write_bytecode = True
sys.path.insert(0, str(ROOT / "Tools" / "desktop"))
import smoke


def number(console, name):
    output = console.run("sysctl -n " + name, quiet=True)
    match = re.search(rb"(?m)^([0-9]+)$", output)
    if not match:
        raise RuntimeError(f"missing {name}: {output[-240:]!r}")
    return int(match.group(1))


def cp_times(console, cpus):
    output = console.run("sysctl -n kern.cp_times", quiet=True)
    numbers = rb"[0-9]+(?: +[0-9]+){" + str(cpus * 5 - 1).encode() + rb"}"
    match = re.search(rb"(?m)^ *" + numbers + rb" *$", output)
    if not match:
        raise RuntimeError(f"missing kern.cp_times: {output[-240:]!r}")
    return [int(x) for x in match.group().split()]


def run_benchmark(console, args):
    console.session.deadline = time.monotonic() + 1800
    console.run("mkdir /data/bench", quiet=True)
    before = cp_times(console, args.cpus)
    calls = number(console, "vm.stats.sys.v_syscall")
    script = (
        f"i=0; while [ $i -lt {args.files} ]; do "
        "printf x > /data/bench/w${worker}-$i || exit 1; "
        "i=$((i+1)); done"
    )
    workers = " ".join(
        f"(worker={worker}; {script}; echo $? >/tmp/bench-{worker}.exit) &"
        for worker in range(args.workers)
    )
    # One independent user-mode workload checks that a filesystem syscall
    # storm does not suppress genuine AP compute. Keep it outside the file
    # workers' subshell so their wait measures only file creation.
    burn = (f"awk 'BEGIN {{ x=0; for (i=0; i<{args.burn_iterations}; i++) x+=i; print x }}' "
            ">/tmp/bench-cpu.out & ") if args.mixed_cpu else ""
    marker = len(console.log)
    start = time.monotonic()
    console.run(f"{burn}({workers} wait; echo BENCH_DONE) &", quiet=True)
    if not console.until(b"BENCH_DONE\n", start=marker, timeout=1200):
        raise TimeoutError("file creation")
    elapsed = time.monotonic() - start
    after = cp_times(console, args.cpus)
    syscalls = number(console, "vm.stats.sys.v_syscall") - calls
    if args.mixed_cpu:
        console.run("wait; test -s /tmp/bench-cpu.out", quiet=True)
    console.run(
        f"test $(find /data/bench -type f | wc -l) -eq {args.files * args.workers}"
        + " && test \"$(cat /data/bench/w0-0)\" = x",
        quiet=True,
    )
    for worker in range(args.workers):
        console.run(f"test \"$(cat /tmp/bench-{worker}.exit)\" = 0", quiet=True)
    sync_start = time.monotonic()
    console.run("sync", quiet=True)
    sync_seconds = time.monotonic() - sync_start
    percentages = []
    for cpu in range(args.cpus):
        state = [after[cpu * 5 + i] - before[cpu * 5 + i] for i in range(5)]
        total = max(1, sum(state))
        percentages.append([round(100 * x / total, 1) for x in state])
    print(json.dumps({
        "arch": args.arch, "accel": args.accel, "cpus": args.cpus,
        "workers": args.workers, "files_per_worker": args.files,
        "create_seconds": round(elapsed, 3), "sync_seconds": round(sync_seconds, 3),
        "syscalls": syscalls, "cpu_user_nice_system_intr_idle_percent": percentages,
        "mixed_cpu": args.mixed_cpu,
        "kernel": str(args.kernel),
    }), flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--arch", choices=("arm64", "x86_64"), required=True)
    parser.add_argument("--accel", choices=("hvf", "tcg"), required=True)
    parser.add_argument("--kernel", type=Path, required=True)
    parser.add_argument("--qemu", type=Path)
    parser.add_argument("--cpus", type=int, choices=(1, 2, 4), required=True)
    parser.add_argument("--workers", type=int, choices=(1, 2, 4), default=4)
    parser.add_argument("--files", type=int, default=2000)
    parser.add_argument("--mixed-cpu", action="store_true",
                        help="run an independent awk compute process during file creation")
    parser.add_argument("--burn-iterations", type=int, default=30_000_000)
    args = parser.parse_args()
    if not 1 <= args.files <= 5000:
        parser.error("--files must be between 1 and 5000")
    if not 1 <= args.burn_iterations <= 100_000_000:
        parser.error("--burn-iterations must be between 1 and 100000000")
    if args.arch == "x86_64" and args.accel == "hvf":
        parser.error("amd64 HVF requires an amd64 host")
    args.kernel = args.kernel.resolve(strict=True)
    with tempfile.TemporaryDirectory(prefix="pkg-syscalls-", dir=ROOT / ".build") as work:
        disk = Path(work) / "disk.raw"
        subprocess.run([sys.executable, str(ROOT / "Tools" / "data-disk.py"),
                        "--desktop", "--size-gib", "4", str(disk)], check=True)
        original_command = smoke.command

        def hidden_command(*command_args, **kwargs):
            return original_command(*command_args, **kwargs) + ["-display", "none"]

        smoke.command = hidden_command
        smoke.graphics = lambda console, _directory, _args, _http=None: run_benchmark(console, args)
        sys.argv = ["smoke.py", args.arch, "--xfce", "--accel", args.accel,
                    "--cpus", str(args.cpus), "--packages", "--hold",
                    "--data-disk", str(disk), "--kernel", str(args.kernel)]
        if args.qemu:
            sys.argv += ["--qemu", str(args.qemu.resolve(strict=True))]
        smoke.main()


if __name__ == "__main__":
    main()
