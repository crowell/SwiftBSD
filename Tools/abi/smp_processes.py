#!/usr/bin/env python3
"""Compare forked CPU workloads on FreeBSD GENERIC and SwiftBSD in isolated QEMU guests."""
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
    program = "/usr/bin/smpfork-probe"
    if digest:
        program = "/tmp/smpfork-probe"
        send("tar -xf /dev/vtbd1 -C /tmp smpfork-probe && echo UNPACK-''OK || echo SETUP-''FAILED")
        until(b"UNPACK-OK")
        send(f'test "$(sha256 -q {program})" = {digest} && echo ELF-\'\'OK || echo SETUP-\'\'FAILED')
        until(b"ELF-OK")
    send(f"sysctl kern.smp.cpus kern.clockrate && {program} && echo SMP-''OK || echo SETUP-''FAILED")
    until(b"SMP-OK", 120)


def results(text, cpus, swift):
    """Reject serialized work even when migration puts ticks on all CPUs."""
    lines = text.replace("\r", "").splitlines()
    if lines.count(f"process SMP cpus={cpus}") != 1 or lines.count("process SMP probe passed") != 1:
        raise ValueError("incorrect CPU count or incomplete SMP workload")
    start = lines.index(f"process SMP cpus={cpus}")
    end = lines.index("process SMP probe passed")
    markers = lines[start:end]
    stats = re.search(r"^kern\.clockrate: .*stathz = (\d+)", "\n".join(lines), re.M)
    if not stats or not int(stats[1]):
        raise ValueError("missing statistics clock frequency")
    hz = int(stats[1])
    cases = [(n, 0) for n in (1, 2, 4) if n <= cpus] + [(cpus, 1)]
    positions = [i for i, line in enumerate(markers) if line.startswith("processes=")]
    if len(positions) != len(cases):
        raise ValueError("unexpected number of process measurements")
    rows = []
    for index, (workers, pinned) in zip(positions, cases):
        header = re.fullmatch(r"processes=(\d+) pinned=([01]) wall-us=(\d+) user-us=(\d+) mask=(\d+)",
                              markers[index])
        if not header or (int(header[1]), int(header[2])) != (workers, pinned):
            raise ValueError(f"incorrect workload for {workers} workers, pinned={pinned}")
        wall, user, mask = map(int, header.groups()[2:])
        if min(wall, user, mask) == 0 or mask >= 1 << cpus or (pinned and mask != (1 << cpus) - 1):
            raise ValueError("invalid elapsed time, user time or observed CPU mask")
        # The last row is the aggregate kern.cp_time. Allow one statclock
        # tick per core between the two sysctls, with extra slack for TCG.
        samples = markers[index + 1:index + 2 + cpus]
        ticks = [re.fullmatch(r"ticks (\d+) (\d+) (\d+) (\d+) (\d+) (\d+)", line) for line in samples]
        if len(ticks) != cpus + 1 or any(not m or int(m[1]) != i for i, m in enumerate(ticks)):
            raise ValueError("missing or malformed CPU states")
        cores = [tuple(map(int, m.groups()[1:])) for m in ticks]
        cpu_user = [c[0] + c[1] for c in cores[:-1]]
        if abs(sum(cpu_user) - sum(cores[-1][:2])) > cpus * 2:
            raise ValueError("aggregate user ticks disagree with per-CPU counters")
        expected = user * hz / 1_000_000
        if abs(sum(cpu_user) - expected) > max(cpus * 2, expected * 0.25):
            raise ValueError("user ticks disagree with wait4 child time")
        if workers > 1:
            # Wall speedups depend on host load and emulator scheduling.
            # Require overlapping execution in both independent readings.
            if user <= wall * 1.1 or sum(cpu_user) <= 1.1 * wall * hz / 1_000_000:
                raise ValueError(f"serialized {workers}-process workload, pinned={pinned}")
            if sum(t > 0 for t in cpu_user) < workers:
                raise ValueError(f"too few active CPUs for {workers} workers")
        rows.append((workers, pinned, wall, user, mask, cpu_user))
    # SwiftBSD reports the first observed overlap once per boot. The
    # shell can already have overlapped with its sysctl child.
    if swift and cpus > 1 and "SMP parallel user processes" not in lines:
        raise ValueError("no overlapping process intervals observed by the SwiftBSD scheduler")
    return rows


def report(log, cpus, swift):
    data = log.read_text(errors="replace")
    rows = results(data, cpus, swift)
    placements = [tuple(map(int, item)) for item in re.findall(
        r"^placement processes=(\d+) pinned=([01]) migrations=(\d+)$",
        data.replace("\r", ""), re.M)]
    if len(placements) != len(rows) or any(
            (workers, pinned) != (place_workers, place_pinned) or
            (pinned and changes != 0)
            for (workers, pinned, *_), (place_workers, place_pinned, changes)
            in zip(rows, placements)):
        raise ValueError(f"missing or invalid placement samples in {log}")
    for (workers, pinned, wall, user, mask, ticks), (_, _, changes) in zip(rows, placements):
        print(f"{log.stem} workers={workers} pinned={pinned} wall={wall / 1000:.1f}ms "
              f"speedup={rows[0][2] / wall:.2f}x user/wall={user / wall:.2f} "
              f"mask={mask:#x} migrations={changes} user_ticks={ticks}", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--arch", choices=reference.RELEASE, required=True)
    parser.add_argument("--cpus", choices=(1, 2, 4), type=int, nargs="+", default=[1, 2, 4])
    parser.add_argument("--only", choices=("swiftbsd", "freebsd"))
    parser.add_argument("--kernel", type=Path)
    parser.add_argument("--packages-kernel", action="store_true",
                        help="boot the package kernel with the base process probe image")
    parser.add_argument("--accel", choices=("tcg", "hvf"), default="tcg")
    parser.add_argument("--image", type=Path, help="reuse a volume containing /usr/bin/smpfork-probe")
    parser.add_argument("--clang", default=".tools/swift/usr/bin/clang")
    parser.add_argument("--fetch", action="store_true", help="allow verified mini-memstick download")
    parser.add_argument("--firmware", type=Path, default=os.getenv("QEMU_FIRMWARE"))
    parser.add_argument("--qemu")
    parser.add_argument("--log-dir", type=Path, default=reference.CACHE)
    args = parser.parse_args()
    memory_mib = 4096 if args.packages_kernel else 2048
    cpu = args.arch
    arm = cpu == "arm64"
    if args.accel == "hvf" and not arm:
        parser.error("amd64 HVF needs an amd64 host")
    qemu = shutil.which(args.qemu or ("qemu-system-aarch64" if arm else "qemu-system-x86_64"))
    if not qemu:
        parser.error("Install the matching QEMU emulator")
    build = reference.BUILD if arm else reference.BUILD / "x86_64"
    kernel = args.kernel or build / (("xfce-packages-hvf.elf" if args.accel == "hvf" else
                                      "xfce-packages.elf") if arm and args.packages_kernel else
                                     "XfcePackages.img" if args.packages_kernel else
                                     "base-hvf.elf" if arm and args.accel == "hvf" else
                                     "base.elf" if arm else "Full.img")
    if args.only != "freebsd" and not kernel.is_file():
        parser.error(f"Build {kernel} or pass --kernel")
    args.log_dir.mkdir(exist_ok=True, parents=True)
    reference.CACHE.mkdir(exist_ok=True, parents=True)
    with tempfile.TemporaryDirectory(dir=reference.CACHE) as temp:
        work = Path(temp)
        image = args.image or work / "smpfork.img"
        if not args.image:
            build_image = runpy.run_path("Tests/threads.py")["build"]
            build_image(args.clang, build / "base.txz", image, (("smpfork", "Tests/smp-processes.c"),))
        program = reference.programs(image, cpu)["smpfork"]
        digest = hashlib.sha256(program).hexdigest()
        print(f"{cpu} process SMP probe SHA256 {digest}", flush=True)
        if args.only != "swiftbsd":
            disk = reference.media(cpu, args.fetch, work)
            payload = work / "smpfork.tar"
            reference.payload(payload, {"smpfork": program})
            firmware = args.firmware or Path(qemu).resolve().parents[1] / "share/qemu"
            for cpus in args.cpus:
                log = args.log_dir / f"smp-processes-{cpu}-{cpus}-freebsd.log"
                print(f"Booting FreeBSD, log {log}", flush=True)
                accelerator = "hvf" if args.accel == "hvf" else "tcg,thread=multi"
                argv = reference.command(cpu, qemu, firmware, disk, payload, accelerator,
                                         memory_mib=memory_mib, cpus=cpus)
                if not arm:
                    # Match the CPU features advertised by the SwiftBSD VM.
                    argv[argv.index("-cpu") + 1] = "max,-avx,-fsgsbase"
                reference.run(cpu, argv, log, volume_mib=8,
                              exercise=lambda send, until: exercise(send, until, digest))
                report(log, cpus, False)
        if args.only != "freebsd":
            for cpus in args.cpus:
                log = args.log_dir / f"smp-processes-{cpu}-{cpus}-swiftbsd.log"
                print(f"Booting SwiftBSD, log {log}", flush=True)
                argv = top.swift_command(arm, qemu, kernel, image, cpus)
                argv[argv.index("-accel") + 1] = "hvf" if args.accel == "hvf" else "tcg,thread=multi"
                argv[argv.index("-m") + 1] = f"{memory_mib}M"
                if arm and (args.packages_kernel or args.accel == "hvf"):
                    argv += ["-device", "virtio-rng-device"]
                if args.packages_kernel and not arm:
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
                report(log, cpus, not args.packages_kernel)


if __name__ == "__main__":
    try:
        main()
    except (KeyError, ValueError, RuntimeError, OSError, subprocess.SubprocessError) as error:
        sys.exit(str(error))
