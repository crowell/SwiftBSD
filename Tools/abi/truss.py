#!/usr/bin/env python3
"""Run the unmodified FreeBSD 15.2 truss on its own children in two disposable guests."""
import argparse
import hashlib
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile

import reference
import top


CASES = {
    "echo": "/bin/echo trace-data",
    "fork": "-f /bin/sh -c '/bin/echo traced | /usr/bin/tr a-z A-Z; exit 33'",
    "signal": "/bin/sh -c 'trap \"echo forwarded\" USR1; kill -USR1 $$; echo resumed'",
    "count": "-c /usr/bin/true",
}


def exercise(send, until, digest=None):
    program = "/usr/bin/truss"
    if digest:
        program = "/tmp/truss-probe"
        send("tar -xf /dev/vtbd1 -C /tmp truss-probe && echo UNPACK-''OK || echo SETUP-''FAILED")
        until(b"UNPACK-OK")
        send(f'test "$(sha256 -q {program})" = {digest} && echo ELF-\'\'OK || echo SETUP-\'\'FAILED')
        until(b"ELF-OK")
    send("stty -echo; echo TRACE-''READY")
    until(b"TRACE-READY")
    for tag, args in CASES.items():
        send(f"echo BEGIN-''{tag}; {program} {args}; echo END-''{tag}-$?; echo DONE-''{tag}")
        until(f"DONE-{tag}".encode(), 60)


def check(log):
    text = log.read_bytes().replace(b"\r", b"").decode("utf-8", "replace")
    reports = {}
    for tag in CASES:
        body = text.partition(f"\nBEGIN-{tag}\n")[2]
        lines, ok, _ = body.partition(f"\nEND-{tag}-0\n")
        if not ok:
            raise ValueError(f"truss {tag} did not finish successfully in {log}")
        reports[tag] = lines
    echo = reports["echo"]
    if not (re.search(r'^writev\(1,\[\{"trace-data",10\}.*=\s*11\b', echo, re.M)
            and echo.count("process exit, rval = 0") == 1):
        raise ValueError(f"missing writev arguments, result or exit in {log}")
    fork = reports["fork"]
    children = re.findall(r"^\s*(\d+): <new process>", fork, re.M)
    reaped = re.findall(r"wait4\(-1,\{ EXITED,val=0 \}.*=\s*(\d+) ", fork)
    if (len(set(children)) != 2 or sorted(children) != sorted(reaped)
            or not re.search(r'execve\("/bin/echo".*EJUSTRETURN', fork)
            or not re.search(r'execve\("/usr/bin/tr".*EJUSTRETURN', fork)
            or "\nTRACED\n" not in fork or fork.count("process exit, rval = 0") != 2
            or fork.count("process exit, rval = 33") != 1):
        raise ValueError(f"incorrect follow-fork events or wait results in {log}")
    signal = reports["signal"]
    if ("SIGNAL 30 (SIGUSR1)" not in signal or "\nforwarded\n" not in signal
            or "\nresumed\n" not in signal or "process exit, rval = 0" not in signal):
        raise ValueError(f"signal was lost or delivered incorrectly in {log}")
    if not re.search(r"^mmap\s+\d+\.\d+\s+[1-9]\d*\s+\d+", reports["count"], re.M):
        raise ValueError(f"missing syscall statistics in {log}")
    print(f"{log.stem} passed echo, pipeline, signal and count checks", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--arch", choices=reference.RELEASE, required=True)
    parser.add_argument("--cpus", type=int, choices=range(1, 5), default=1)
    parser.add_argument("--only", choices=("swiftbsd", "freebsd"))
    parser.add_argument("--kernel", type=Path)
    parser.add_argument("--image", type=Path)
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
    image = args.image or build / "base.img"
    if args.only != "freebsd" and not kernel.is_file():
        parser.error(f"Build {kernel} or pass --kernel")
    args.log_dir.mkdir(exist_ok=True, parents=True)
    reference.CACHE.mkdir(exist_ok=True, parents=True)
    path = "/usr/bin/truss"
    program = reference.programs(image, cpu, include=(path.encode(),))[path]
    digest = hashlib.sha256(program).hexdigest()
    print(f"{cpu} {path} SHA256 {digest}", flush=True)
    if args.only != "swiftbsd":
        with tempfile.TemporaryDirectory(dir=reference.CACHE) as temp:
            work = Path(temp)
            disk = reference.media(cpu, args.fetch, work)
            payload = work / "truss.tar"
            reference.payload(payload, {"truss": program})
            firmware = args.firmware or Path(qemu).resolve().parents[1] / "share/qemu"
            log = args.log_dir / f"truss-{cpu}-freebsd.log"
            argv = reference.command(cpu, qemu, firmware, disk, payload, "tcg", cpus=args.cpus)
            reference.run(cpu, argv, log, volume_mib=8,
                          exercise=lambda send, until: exercise(send, until, digest))
            check(log)
    if args.only != "freebsd":
        log = args.log_dir / f"truss-{cpu}-swiftbsd.log"
        argv = top.swift_command(arm, qemu, kernel, image, args.cpus)
        with reference.console(argv, log) as (guest, _, send, until):
            until(b"RETURN for /bin/sh:")
            send("")
            until(b" # ")
            exercise(send, until)
            send("/sbin/reboot -pq")
            if guest.wait(timeout=25):
                raise RuntimeError(f"SwiftBSD shutdown failed, see {log}")
        check(log)


if __name__ == "__main__":
    try:
        main()
    except (KeyError, ValueError, RuntimeError, OSError, subprocess.SubprocessError) as error:
        sys.exit(str(error))
