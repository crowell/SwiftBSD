#!/usr/bin/env python3
"""Run the small-file workload on stock FreeBSD 15.2 GENERIC in QEMU.

Use the same --cpus, --workers and --files values as pkg_syscalls.py. The
release memstick remains read-only; the benchmark formats a fresh private
VirtIO disk as UFS for every run. FreeBSD and SwiftBSD use different
filesystems, so this is a system-level reference, not a filesystem-only A/B.
"""
import argparse
import io
import json
import os
from pathlib import Path
import re
import shutil
import sys
import tempfile
import time
import tarfile

ROOT = Path(__file__).resolve().parents[2]
sys.dont_write_bytecode = True
sys.path.insert(0, str(ROOT / "Tools" / "abi"))
import reference


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--arch", choices=("arm64", "amd64"), required=True)
    parser.add_argument("--accel", choices=("hvf", "tcg"), required=True)
    parser.add_argument("--cpus", type=int, choices=(1, 2, 4), required=True)
    parser.add_argument("--workers", type=int, choices=(1, 2, 4), default=4)
    parser.add_argument("--files", type=int, default=2000)
    parser.add_argument("--fetch", action="store_true", help="fetch SHA-256 pinned FreeBSD release media")
    parser.add_argument("--qemu", type=Path)
    parser.add_argument("--firmware", type=Path, default=os.getenv("QEMU_FIRMWARE"))
    args = parser.parse_args()
    if args.arch == "amd64" and args.accel == "hvf":
        parser.error("amd64 HVF requires an amd64 host; use --accel tcg here")
    if not 1 <= args.files <= 5000:
        parser.error("--files must be between 1 and 5000")
    qemu = args.qemu or shutil.which("qemu-system-aarch64" if args.arch == "arm64" else "qemu-system-x86_64")
    if not qemu:
        parser.error("Install QEMU or provide --qemu")
    firmware = args.firmware or Path(qemu).resolve().parents[1] / "share/qemu"
    reference.CACHE.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="stock-file-create-", dir=reference.CACHE) as temp:
        work = Path(temp)
        disk = reference.media(args.arch, args.fetch, work)
        payload = work / "bench.tar"
        worker = (
            f"i=0; while [ $i -lt {args.files} ]; do "
            "printf x > /mnt/bench/w${worker}-$i || exit 1; "
            "i=$((i+1)); done"
        )
        launch = "#!/bin/sh\n"
        for index in range(args.workers):
            launch += f"(worker={index}; {worker}; echo $? >/tmp/bench-{index}.exit) &\n"
        launch += "wait\necho BENCH-DONE\n"
        data = launch.encode("ascii")
        with tarfile.open(payload, "w") as archive:
            entry = tarfile.TarInfo("bench.sh")
            entry.size = len(data)
            entry.mode = 0o755
            archive.addfile(entry, io.BytesIO(data))
        data = work / "data.raw"
        with data.open("wb") as raw:
            raw.truncate(4 << 30)
        command = reference.command(args.arch, str(qemu), firmware, disk, payload,
                                    args.accel, memory_mib=6144, cpus=args.cpus)
        command += ["-drive", f"file={data},if=virtio,format=raw"]
        durations = {}

        def exercise(send, until):
            send("newfs -U -O 2 /dev/vtbd2 >/tmp/newfs.log 2>&1 && "
                 "mount /dev/vtbd2 /mnt && mkdir /mnt/bench && echo DISK-''READY || echo SETUP-''FAILED")
            until(b"DISK-READY", 120)
            send("tar -xf /dev/vtbd1 -C /tmp && echo SCRIPT-''READY || echo SETUP-''FAILED")
            until(b"SCRIPT-READY", 30)
            send("echo BEFORE-''COUNTERS; sysctl -n kern.cp_times; "
                 "sysctl -n vm.stats.sys.v_syscall; echo BEFORE-''END")
            until(b"BEFORE-END", 30)
            start = time.monotonic()
            # The script is staged on the read-only payload disk so guest
            # serial input contributes only one short launch command.
            send("/bin/sh /tmp/bench.sh &")
            until(b"BENCH-DONE", 1200)
            durations["create_seconds"] = round(time.monotonic() - start, 3)
            send("echo AFTER-''COUNTERS; sysctl -n kern.cp_times; "
                 "sysctl -n vm.stats.sys.v_syscall; echo AFTER-''END")
            until(b"AFTER-END", 30)
            checks = " && ".join(f'test "$(cat /tmp/bench-{i}.exit)" = 0' for i in range(args.workers))
            send(f'test "$(find /mnt/bench -type f | wc -l)" -eq {args.files * args.workers} '
                 f'&& test "$(cat /mnt/bench/w0-0)" = x && {checks} '
                 "&& echo VERIFY-''OK || echo VERIFY-''BAD")
            until(b"VERIFY-OK", 120)
            start = time.monotonic()
            send("sync; echo SYNC-''DONE")
            until(b"SYNC-DONE", 1200)
            durations["sync_seconds"] = round(time.monotonic() - start, 3)

        log = work / "console.log"
        output = reference.run(args.arch, command, log, volume_mib=8, timeout=1800, exercise=exercise)
        def counters(label):
            pattern = (rb"\n" + label.encode() + rb"-COUNTERS\n"
                       + rb"([0-9]+(?: +[0-9]+){" + str(args.cpus * 5 - 1).encode() + rb"})\n"
                       + rb"([0-9]+)\n" + label.encode() + rb"-END\n")
            match = re.search(pattern, output)
            if not match:
                raise RuntimeError(f"missing {label} counters: {output[-1200:]!r}")
            return [int(x) for x in match.group(1).split()], int(match.group(2))
        before, calls = counters("BEFORE")
        after, completed = counters("AFTER")
        percentages = []
        for cpu in range(args.cpus):
            state = [after[cpu * 5 + i] - before[cpu * 5 + i] for i in range(5)]
            total = max(1, sum(state))
            percentages.append([round(100 * x / total, 1) for x in state])
        print(json.dumps({
            "os": "FreeBSD 15.2-RELEASE GENERIC", "filesystem": "UFS2 soft updates",
            "arch": args.arch, "accel": args.accel, "cpus": args.cpus,
            "workers": args.workers, "files_per_worker": args.files,
            "syscalls": completed - calls,
            "cpu_user_nice_system_intr_idle_percent": percentages,
            **durations,
        }), flush=True)


if __name__ == "__main__":
    main()
