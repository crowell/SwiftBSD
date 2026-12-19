#!/usr/bin/env python3
"""Stage once, then compare offline extraction of signed FreeBSD Xfce packages.

Create a private package disk with --mode prefetch. Clone that disk with
`cp -c` on APFS (or `cp --reflink=auto` on Linux) before each --mode install
run, using the same disk snapshot for the baseline and candidate kernels.
--mode verify reboots an installed disk, checks package hashes and Xfce.
Every disk path must be a regular file under this checkout's .build tree.
"""
import argparse
import re
import subprocess
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.dont_write_bytecode = True
sys.path.insert(0, str(ROOT / "Tools" / "desktop"))
import smoke


def execute(console, command):
    return console.run(command, quiet=True).decode(errors="replace")


def cp_times(console, cpus):
    output = execute(console, "sysctl -n kern.cp_times")
    pattern = r"(?m)^ *((?:[0-9]+ +){" + str(cpus * 5 - 1) + r"}[0-9]+) *$"
    match = re.search(pattern, output)
    if not match:
        raise RuntimeError("missing kern.cp_times: " + output[-240:])
    return [int(x) for x in match.group(1).split()]


def profile(console):
    lines = re.findall(rb"(?m)^PERF (.+)$", console.log)
    if not lines:
        return None
    return {name.decode(): int(value, 16) for name, value in
            re.findall(rb"([A-Za-z]+)=0x([0-9a-f]+)", lines[-1])}


def graphics(console, directory, guest_args, *, args):
    console.session.deadline = time.monotonic() + 1800
    if args.mode in ("install", "verify") and args.gui:
        from session import prepare, launch, open_desktop_apps
        prepare(console, persistent=True)
        smoke.start_xorg(console)
        launch(console, directory)
        open_desktop_apps(console, directory, interactive=True)
    if args.mode == "prefetch":
        execute(console, "pkg update -f")
        result = execute(console, "pkg fetch -y -d xfce4-session xfce4-terminal")
        print(result[-1600:], flush=True)
        print(execute(console, "find /data/cache -name '*.pkg' | wc -l; df -hi /data"), flush=True)
        execute(console, "sync")
        return
    if args.mode == "verify":
        execute(console, "pkg info -e xfce4-session && pkg info -e xfce4-terminal")
        execute(console, "pkg check -s -a")
        print(execute(console, "df -hi /data; test -x /usr/local/bin/xfce4-terminal"), flush=True)
        print("PASS cold boot, Xfce session and installed package integrity", flush=True)
        return
    # Keep all downloaded archives and the catalog from the same prepared
    # snapshot. Disable guest outbound traffic to catch accidental fetching.
    print(execute(console, "find /data/cache -name '*.pkg' | wc -l; df -hi /data"), flush=True)
    execute(console, "rm -f /tmp/extract.done /data/extract.log")
    before = cp_times(console, args.cpus)
    profile_before = profile(console)
    marker = len(console.log)
    start = time.monotonic()
    execute(console, "(pkg -o REPO_AUTOUPDATE=false install -y xfce4-session xfce4-terminal "
            ">/data/extract.log 2>&1; echo $? >/tmp/extract.done; echo EXTRACT_DONE) &")
    if not console.until(b"EXTRACT_DONE\n", start=marker, timeout=1200):
        raise TimeoutError("pkg install")
    elapsed = time.monotonic() - start
    after = cp_times(console, args.cpus)
    profile_after = profile(console)
    status = execute(console, "cat /tmp/extract.done")
    done = re.search(r"(?m)^([0-9]+)$", status)
    if not done:
        raise RuntimeError("missing pkg exit status")
    print("EXTRACTION_SECONDS", round(elapsed, 3), "EXIT", done.group(1), flush=True)
    states = []
    for cpu in range(args.cpus):
        delta = [after[cpu * 5 + i] - before[cpu * 5 + i] for i in range(5)]
        total = max(1, sum(delta))
        states.append([round(100 * value / total, 1) for value in delta])
    print("CPU_USER_NICE_SYSTEM_INTR_IDLE_PERCENT", states, flush=True)
    if profile_before is not None and profile_after is not None:
        hz = profile_after["hz"]
        elapsed_ticks = {key: profile_after[key] - profile_before[key] for key in profile_after
                         if key != "hz"}
        print("PROFILE_COUNTER_DELTAS", elapsed_ticks, flush=True)
        print("PROFILE_SECONDS", {key: round(value / hz, 3) for key, value in
                                  elapsed_ticks.items() if key.endswith("T")}, flush=True)
    output = execute(console, "tail -c 1600 /data/extract.log")
    print(output, flush=True)
    if done.group(1) != "0":
        raise RuntimeError("pkg install failed")
    execute(console, "test -s /data/extract.log && "
            "! grep -Ei 'sqlite error|Cannot install .*installed as .*pkgnew' /data/extract.log")
    execute(console, "pkg info -e xfce4-session && pkg info -e xfce4-terminal")
    started = time.monotonic()
    execute(console, "sync")
    print("SYNC_SECONDS", round(time.monotonic() - started, 3), flush=True)
    print(execute(console, "df -hi /data"), flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--mode", choices=("prefetch", "install", "verify"), required=True)
    parser.add_argument("--arch", choices=("arm64", "x86_64"), required=True)
    parser.add_argument("--accel", choices=("hvf", "tcg"), required=True)
    parser.add_argument("--cpus", type=int, choices=(1, 2, 4), required=True)
    parser.add_argument("--kernel", type=Path, required=True)
    parser.add_argument("--disk", type=Path, required=True)
    parser.add_argument("--qemu", type=Path)
    parser.add_argument("--gui", action="store_true")
    args = parser.parse_args()
    args.kernel = args.kernel.resolve(strict=True)
    disk_root = (ROOT / ".build").resolve()
    args.disk = args.disk.expanduser()
    args.disk = args.disk.parent.resolve() / args.disk.name
    if not args.disk.is_relative_to(disk_root) or args.disk.is_symlink():
        parser.error("--disk must be a non-symlink path under this checkout's .build")
    if args.mode == "prefetch":
        if args.disk.exists():
            parser.error("prefetch needs a new private disk path")
        args.disk.parent.mkdir(parents=True, exist_ok=True)
        subprocess.run([sys.executable, str(ROOT / "Tools" / "data-disk.py"),
                        "--desktop", "--size-gib", "16", str(args.disk)], check=True)
    elif not args.disk.is_file() or args.disk.stat().st_nlink != 1:
        parser.error("install/verify needs a single-link regular disk cloned from prefetch")
    original_command = smoke.command

    def hidden_command(*command_args, **kwargs):
        command = original_command(*command_args, **kwargs) + ["-display", "none"]
        if args.mode != "prefetch":
            i = command.index("-netdev") + 1
            command[i] = command[i].replace("user,id=net0", "user,id=net0,restrict=on")
        return command

    smoke.command = hidden_command
    smoke.graphics = lambda console, directory, guest_args, http=None: graphics(
        console, directory, guest_args, args=args)
    sys.argv = ["smoke.py", args.arch, "--xfce", "--accel", args.accel,
                "--cpus", str(args.cpus), "--packages", "--online", "--hold",
                "--data-disk", str(args.disk), "--kernel", str(args.kernel)]
    if args.qemu:
        sys.argv += ["--qemu", str(args.qemu.resolve(strict=True))]
    smoke.main()
    if args.mode == "verify":
        subprocess.run([sys.executable, str(ROOT / "Tools" / "data-disk.py"),
                        "--check", "--desktop", str(args.disk)], check=True)


if __name__ == "__main__":
    main()
