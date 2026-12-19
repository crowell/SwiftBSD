#!/usr/bin/env python3
"""Exercise the release top(1) on matching SwiftBSD and FreeBSD 15.2 SMP guests."""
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


def exercise(send, until, program=None):
    def shell(command):
        send(command + " && echo TOP-''OK || echo SETUP-''FAILED")
        until(b"TOP-OK", 30)

    shell("stty -echo rows 30 cols 132 && export TERM=xterm")
    shell('test "$(stty size)" = "30 132"')
    if program:
        shell("sha256 /usr/bin/top")
        checksum = hashlib.sha256(program).hexdigest()
        shell("tar -xf /dev/vtbd1 -C /tmp hot-probe")
        executable = "/tmp/hot-probe"
        shell(f'test "$(sha256 -q {executable})" = {checksum}')
    else:
        executable = "/usr/bin/hot-probe"
    sysctls = "sysctl kern.ccpu kern.fscale kern.clockrate kern.cp_time kern.cp_times hw.ncpu"
    for phase in ("idle", "busy"):
        if phase == "busy":
            send(f"{executable} & job=$!")
            until(b"worker-ready ", 15)
        shell(f"echo BEGIN-{phase} && {sysctls}")
        shell("/usr/bin/top -b -d 3 -s 1 10")
        shell("/usr/bin/top -b -d 3 -s 1 -H -T -P 10")
        send("/usr/bin/top -i -s 1 10 && echo QUIT-''OK || echo SETUP-''FAILED")
        for key in (b'P', b'H', b'q'):
            until(b"WCPU COMMAND", 15)
            # xterm delta refresh revisits the first line (load and clock).
            # Wait for the timer before each keyboard-triggered repaint.
            until(b"\x1b[1;", 15)
            send(key)
        until(b"QUIT-OK", 15)
        shell(f"echo END-{phase}")
    shell("kill $job")


def swift_command(arm, qemu, kernel, image, cpus):
    if any("," in str(path) for path in (kernel, image)):
        raise ValueError("QEMU image paths cannot contain commas")
    argv = [qemu, "-accel", "tcg", "-m", "2G", "-smp", str(cpus), "-display", "none",
            "-monitor", "none", "-serial", "stdio", "-no-reboot", "-nic", "none"]
    if arm:
        argv += ["-machine", "virt,gic-version=2", "-cpu", "max", "-kernel", kernel,
                 "-global", "virtio-mmio.force-legacy=true"]
    else:
        argv += ["-machine", "pc", "-cpu", "max,-avx,-fsgsbase",
                 "-drive", f"file={kernel},format=raw,if=ide,snapshot=on"]
    address = "0x80000000" if arm else "0x40000000"
    return argv + ["-device", f"loader,file={image},addr={address},force-raw=on"]


def require(condition, message):
    if not condition:
        raise ValueError(message)


def cpu_lines(frame, cpus):
    pattern = (r"^CPU(?: (\d+))?: +([\d.]+)% user, +([\d.]+)% nice, +([\d.]+)% system,"
               r" +([\d.]+)% interrupt, +([\d.]+)% idle$")
    rows = re.findall(pattern, frame, re.M)
    expected = [str(i) for i in range(cpus)] if cpus else [""]
    require([row[0] for row in rows] == expected, f"wrong CPU lines for {expected}: {rows}")
    totals = [list(map(float, row[1:])) for row in rows]
    require(all(abs(sum(row) - 100) <= 0.3 for row in totals), f"inconsistent CPU shares {totals}")
    return totals


def sample(section, cpus, pid):
    # Three batch process samples, three thread samples, then three distinct
    # interactive screens (initial, P, H). q must give the shell control back.
    screens = section.split("\x1b[H\x1b[2J")
    require(len(screens) == 4 and "QUIT-OK" in screens[-1], "missing interactive redraw or quit")
    batch, *interactive = screens
    frames = re.split(r"^last pid: +\d+; +load averages:", batch, flags=re.M)[1:]
    require(len(frames) == 6, f"expected six batch frames, got {len(frames)}")
    shares = []
    for i, frame in enumerate(frames):
        threads = i >= 3
        require((" threads:" if threads else " processes:") in frame, "wrong batch view")
        require("WCPU COMMAND" in frame and re.search(r"^Mem: .*Active.*Free", frame, re.M),
                "missing batch header or memory statistics")
        shares.append(cpu_lines(frame, cpus if threads else 0))
    for i, screen in enumerate(interactive):
        require((" threads:" if i == 2 else " processes:") in screen, "wrong interactive view")
        require(("CPU:" if i == 0 else f"CPU {cpus - 1}:") in screen, "P did not change CPU display")
        require("\x1b[1;" in screen.partition("WCPU COMMAND")[2], "missing timed refresh")
    # The initial sample of each invocation includes time since boot.
    # Compare only the two one-second deltas.
    user = (shares[1][0][0] + shares[2][0][0]) / 2
    core = (shares[4][1][0] + shares[5][1][0]) / 2
    # CPU 0 can spend its time waiting for CPU 1 to return to the kernel.
    # Charging that wait to the system would show two fully occupied cores.
    for cpu in range(cpus):
        if pid and cpu == 1:
            continue
        idle = (shares[4][cpu][-1] + shares[5][cpu][-1]) / 2
        require(idle > 50, f"unexpected load on CPU {cpu} ({idle:.1f}% idle)")
    if not pid:
        require("hot-probe" not in batch and shares[2][0][-1] > 50, "idle baseline is busy")
    else:
        process = [line.split() for line in frames[2].splitlines() if line.endswith(" hot-probe")]
        require(len(process) == 1 and process[0][:3] == [pid, "root", "2"], "wrong PID or thread count")
        require(float(process[0][-2].rstrip("%")) > 0 and process[0][-3] != "0:00",
                "process WCPU or TIME did not advance")
        threads = [line.split() for line in frames[5].splitlines() if " hot-probe{" in line]
        require(len(threads) == 2 and threads[0][0] != threads[1][0], "expected two distinct TIDs")
        workers = {row[-1]: float(row[-2].rstrip("%")) for row in threads}
        require(workers.keys() == {"hot-probe{burn}", "hot-probe{wait}"} and
                workers["hot-probe{burn}"] > workers["hot-probe{wait}"],
                f"wrong thread accounting {workers}")
        require("hot-probe{burn}" in interactive[-1], "missing interactive worker")
    return user, core


def verify(log, cpus, expected_top=None):
    data = log.read_bytes().replace(b"\r", b"").decode("ascii", "replace")
    if expected_top:
        digest = re.findall(r"^SHA256 \(/usr/bin/top\) = ([0-9a-f]{64})$", data, re.M)
        require(digest == [expected_top], "GENERIC and SwiftBSD have different top binaries")
    pids = re.findall(r"worker-ready (\d+)", data)
    require(len(pids) == 1, "expected just one CPU worker")
    require(not re.search(r"^top:", data, re.M), "top reported a warning")
    phases = []
    for phase in ("idle", "busy"):
        _, start, body = data.partition(f"\nBEGIN-{phase}\n")
        section, end, _ = body.partition(f"\nEND-{phase}\n")
        require(start and end, f"incomplete {phase} phase")
        require(f"hw.ncpu: {cpus}\n" in section and "kern.ccpu: 0\n" in section and
                "kern.fscale: 2048\n" in section and "stathz = 127" in section, "wrong clock or CPU sysctls")
        for key, length in (("kern.cp_time", 5), ("kern.cp_times", 5 * cpus)):
            ticks = section.partition(key + ": ")[2].partition("\n")[0].split()
            require(len(ticks) == length and all(x.isdigit() for x in ticks), f"invalid {key}")
        phases.append(sample(section, cpus, pids[0] if phase == "busy" else None))
    (idle, idle1), (busy, busy1) = phases
    print(f"{log.stem} aggregate user {idle:.1f}% -> {busy:.1f}%, CPU 1 {idle1:.1f}% -> {busy1:.1f}%")
    require(busy > idle + 3 and busy1 > max(50, idle1 + 25), "pinned worker did not raise CPU usage")
    require(abs(busy * cpus - busy1) < 20, "aggregate user usage disagrees with the pinned CPU")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--arch", choices=reference.RELEASE, required=True)
    parser.add_argument("--cpus", type=int, choices=range(2, 5), default=4)
    parser.add_argument("--only", choices=("swiftbsd", "freebsd"))
    parser.add_argument("--kernel", type=Path)
    parser.add_argument("--log-dir", type=Path, default=reference.CACHE)
    parser.add_argument("--image", type=Path, help="reuse a prebuilt test image")
    parser.add_argument("--clang", default=".tools/swift/usr/bin/clang")
    parser.add_argument("--fetch", action="store_true", help="allow verified mini-memstick download")
    parser.add_argument("--firmware", type=Path, default=os.getenv("QEMU_FIRMWARE"))
    parser.add_argument("--qemu")
    parser.add_argument("--accel", choices=("auto", "hvf", "tcg"), default="tcg",
                        help="FreeBSD acceleration mode (SwiftBSD uses TCG)")
    args = parser.parse_args()
    cpu = args.arch
    arm = cpu == "arm64"
    qemu = shutil.which(args.qemu or ("qemu-system-aarch64" if arm else "qemu-system-x86_64"))
    if not qemu:
        parser.error("Install the matching QEMU emulator")
    firmware = args.firmware or Path(qemu).resolve().parents[1] / "share/qemu"
    build = reference.BUILD if arm else reference.BUILD / "x86_64"
    kernel = args.kernel or build / ("base.elf" if arm else "Full.img")
    if args.only != "freebsd" and not kernel.is_file():
        parser.error(f"Missing {kernel}. Run make check-smp or pass --kernel.")
    reference.CACHE.mkdir(exist_ok=True, parents=True)
    args.log_dir.mkdir(exist_ok=True, parents=True)
    with tempfile.TemporaryDirectory(dir=reference.CACHE) as temp:
        work = Path(temp)
        image = args.image or work / "top.img"
        if not args.image:
            build_image = runpy.run_path("Tests/threads.py")["build"]
            build_image(args.clang, build / "base.txz", image, (("hot", "Tests/hot.c"),))
        programs = reference.programs(image, cpu, include=(b"/usr/bin/top",))
        program = programs["hot"]
        top = hashlib.sha256(programs["/usr/bin/top"]).hexdigest()
        print(f"{cpu} /usr/bin/top SHA256 {top}", flush=True)
        if args.only != "swiftbsd":
            disk = reference.media(cpu, args.fetch, work)
            path = work / "hot.tar"
            reference.payload(path, {"hot": program})
            argv = reference.command(cpu, qemu, firmware, disk, path, args.accel, cpus=args.cpus)
            log = args.log_dir / f"top-{cpu}-freebsd.log"
            print(f"Booting FreeBSD GENERIC, log {log}", flush=True)
            reference.run(cpu, argv, log, exercise=lambda send, until: exercise(send, until, program))
            verify(log, args.cpus, top)
        if args.only != "freebsd":
            argv = swift_command(arm, qemu, kernel, image, args.cpus)
            log = args.log_dir / f"top-{cpu}-swiftbsd.log"
            print(f"Booting SwiftBSD, log {log}", flush=True)
            with reference.console(argv, log) as (guest, _, send, until):
                until(b"RETURN for /bin/sh:")
                send("")
                until(b" # ")
                exercise(send, until)
                send("/sbin/reboot -pq")
                if guest.wait(timeout=25):
                    raise RuntimeError(f"SwiftBSD shutdown failed, see {log}")
            verify(log, args.cpus)
        print(f"{cpu} top batch, per-CPU, thread and interactive checks passed")


if __name__ == "__main__":
    try:
        main()
    except (KeyError, ValueError, RuntimeError, OSError, subprocess.SubprocessError) as error:
        sys.exit(str(error))
