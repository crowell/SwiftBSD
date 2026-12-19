#!/usr/bin/env python3
"""Run official FreeBSD GDB against a disposable SwiftBSD package guest.

The disk is modified. Create a fresh one with --create; a supplied existing
disk must be a disposable copy. The staged xfce-pkg.img and package kernel
come from Tools/desktop/stage.py and the normal kernel Makefile targets.

python3 -B Tests/installed_gdb.py --arch arm64 --accel hvf --create --fetch \
    .build/gdb-arm64.raw
python3 -B Tests/installed_gdb.py --arch amd64 --create --fetch \
    .build/gdb-amd64.raw

After GDB is installed, --attach-only checks live PT_ATTACH/PT_DETACH on a
disposable guest without repeating the breakpoint and stepping cases.
"""
import argparse
import base64
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import time
from types import SimpleNamespace

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "Tools/desktop"))
import smoke


def compile_sample(arch, output):
    cpu = "aarch64" if arch == "arm64" else "x86_64"
    clang = ROOT / ".tools/swift/usr/bin/clang"
    subprocess.run([str(clang), f"--target={cpu}-unknown-freebsd15.2",
                    "-fuse-ld=lld", "-nostdlib", "-static", "-fno-stack-protector",
                    "-g", "-O0", f"-fdebug-prefix-map={ROOT / 'Tests'}=/data",
                    "-Wl,-e,_start", "-Wl,--build-id=none",
                    str(ROOT / "Tests/gdb_sample.c"), "-o", str(output)], check=True)


def command(console, line, marker, required):
    start = len(console.log)
    console.send(line + f"; code=$?; echo {marker}=$code")
    console.until((f"\n{marker}=").encode(), start)
    console.until(b"root@swiftbsd:~ # ", start)
    output = bytes(console.log[start:])
    print(output.decode("utf-8", "replace"), flush=True)
    if (f"\n{marker}=0\n").encode() not in output or any(part not in output for part in required):
        raise RuntimeError(f"packaged GDB check failed: {marker}")


def install(console, fetch, seconds):
    if not fetch:
        console.run("pkg info -e gdb")
        return
    console.run("rm -f /data/gdb-install-status")
    console.session.deadline = time.monotonic() + seconds + 60
    try:
        console.run("if pkg info -e gdb; then echo 0 >/data/gdb-install-status; "
                    f"else (timeout -k 2 {seconds} pkg install -y gdb >/data/gdb-install.log 2>&1; "
                    "echo $? >/data/gdb-install-status) & fi")
        for _ in range((seconds + 19) // 20 + 1):
            progress = console.run("if test -s /data/gdb-install-status; then "
                                   "echo GDB-INSTALL-DONE; cat /data/gdb-install-status; "
                                   "else echo GDB-INSTALL-PENDING; tail -n 2 /data/gdb-install.log; fi",
                                   diagnostic=True)
            if b"\nGDB-INSTALL-DONE\n" in progress:
                break
            console.until(None, timeout=20)
        else:
            raise TimeoutError(f"GDB installation exceeded {seconds} seconds")
        try:
            console.run('test "$(cat /data/gdb-install-status)" = 0')
        except RuntimeError:
            console.run("tail -n 25 /data/gdb-install.log", diagnostic=True)
            raise
    finally:
        console.session.deadline = time.monotonic() + 420
    console.run("tail -n 12 /data/gdb-install.log", diagnostic=True)


def attach_exercise(console, arch):
    # Use a shell child so GDB is not the target's parent. This exercises
    # PT_ATTACH, the debugger's wait for SIGSTOP, and PT_DETACH while the
    # original parent still owns the process.
    console.run("sleep 300 </dev/null >/dev/null 2>&1 & "
                "target=$!; echo $target >/data/gdb-attach.pid; kill -0 $target")
    prefix = "timeout -f -k 2 120 /usr/local/bin/gdb -q -batch -ex 'set pagination off' "
    try:
        command(console, prefix + "-p $(cat /data/gdb-attach.pid) "
                "-ex 'info registers' -ex detach", "attach-gdb-status",
                (b"[Inferior 1", b"detached]",
                 b"rip " if arch == "amd64" else b"pc "))
        console.run("kill -0 $(cat /data/gdb-attach.pid)")
    finally:
        console.run("kill $(cat /data/gdb-attach.pid) 2>/dev/null || true", diagnostic=True)


def exercise(console, sample, fetch, arch, attach_only):
    console.run("df -h /data", diagnostic=True)
    install(console, fetch, 900 if arch == "amd64" else 360)
    console.run("pkg info -e gdb && /usr/local/bin/gdb --version", b"GNU gdb")
    if attach_only:
        attach_exercise(console, arch)
        console.run("sync")
        return
    prefix = "timeout -f -k 2 120 /usr/local/bin/gdb -q -batch -ex 'set pagination off' "
    command(console, prefix + "-ex starti -ex 'x/i $pc' -ex 'info registers' "
            "-ex stepi -ex 'bt 4' -ex continue /bin/ls", "ls-gdb-status",
            (b"=>", b"#0", b"exited normally", b"rip " if arch == "amd64" else b"pc "))
    encoded = base64.b64encode(sample.read_bytes()).decode("ascii")
    console.run("rm -f /data/debugger-sample.b64 /data/debugger-sample")
    for start in range(0, len(encoded), 512):
        console.run("printf '%s' '" + encoded[start:start + 512] +
                    "' >>/data/debugger-sample.b64", quiet=True)
    console.run("base64 -d </data/debugger-sample.b64 >/data/debugger-sample && "
                "chmod 755 /data/debugger-sample")
    source = base64.b64encode((ROOT / "Tests/gdb_sample.c").read_bytes()).decode("ascii")
    console.run("rm -f /data/gdb_sample.c.b64 /data/gdb_sample.c")
    for start in range(0, len(source), 512):
        console.run("printf '%s' '" + source[start:start + 512] +
                    "' >>/data/gdb_sample.c.b64", quiet=True)
    console.run("base64 -d </data/gdb_sample.c.b64 >/data/gdb_sample.c && "
                "touch -r /data/debugger-sample /data/gdb_sample.c")
    console.run("/data/debugger-sample; echo sample-exit=$?", b"sample-exit=5")
    command(console, prefix + "-ex 'break add' -ex run -ex 'info registers' "
            "-ex 'bt 3' -ex stepi -ex continue /data/debugger-sample", "sample-gdb-status",
            (b"Breakpoint 1, add", b"#0  add", b"#1  ", b"exited with code 05"))
    console.run("sync")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("disk", type=Path, help="disposable package data disk; modified by this test")
    parser.add_argument("--arch", choices=("arm64", "amd64"), required=True)
    parser.add_argument("--accel", choices=("hvf", "tcg"), default="tcg")
    parser.add_argument("--cpus", type=int, default=4)
    parser.add_argument("--kernel", type=Path)
    parser.add_argument("--staged", type=Path, help="directory containing xfce-pkg.img")
    parser.add_argument("--create", action="store_true", help="create a new 16 GiB disposable disk")
    parser.add_argument("--fetch", action="store_true", help="install official GDB from FreeBSD pkg")
    parser.add_argument("--attach-only", action="store_true", help="exercise GDB attach/detach to a live process")
    args = parser.parse_args()
    if args.arch == "amd64" and args.accel == "hvf":
        parser.error("amd64 HVF is unavailable on this ARM64 host")
    if not 1 <= args.cpus <= 4:
        parser.error("--cpus must be between 1 and 4")
    disk = args.disk.absolute()
    if args.create:
        if disk.exists():
            parser.error("--create requires a nonexistent disk path")
        subprocess.run([sys.executable, str(ROOT / "Tools/data-disk.py"),
                        "--desktop", "--size-gib", "16", str(disk)], check=True)
    elif not disk.is_file():
        parser.error("disk does not exist; pass --create for a new disposable disk")
    abi = "aarch64" if args.arch == "arm64" else "amd64"
    directory = args.staged or ROOT / ".build/xfce" / abi
    kernel = args.kernel or ROOT / (".build/xfce-packages-hvf.elf" if args.accel == "hvf" else
                                  ".build/xfce-packages.elf" if args.arch == "arm64" else
                                  ".build/x86_64/XfcePackages.img")
    qemu = shutil.which("qemu-system-aarch64" if args.arch == "arm64" else "qemu-system-x86_64")
    if not qemu or not kernel.is_file() or not (directory / "xfce-pkg.img").is_file():
        parser.error("QEMU, package kernel or staged xfce-pkg.img is missing")
    profile = SimpleNamespace(
        arch="arm64" if args.arch == "arm64" else "x86_64", cpus=args.cpus,
        accel=args.accel, qemu=qemu, packages=True, system=True, xfce=True,
        x11=True, hold=False, online=True, online_firefox=False, firefox=False,
        firefox_gui=False, apps=False, http=False, vnc=None, boot_check=None,
        reopen=False, disk_gib=None, data_disk=disk, kernel=kernel,
    )
    smoke.prepare_disk = lambda _args, _serial: disk
    with tempfile.TemporaryDirectory(dir=directory) as temp:
        work = Path(temp)
        sample = work / "debugger-sample"
        compile_sample(args.arch, sample)
        smoke.graphics = lambda console, _directory, _args, _http=None: exercise(
            console, sample, args.fetch, args.arch, args.attach_only)
        smoke.smoke(profile, directory, work)
    if args.attach_only:
        print(f"PASS official FreeBSD GDB attach/detach on {args.arch}")
    else:
        print(f"PASS official FreeBSD GDB starti, breakpoint, register, step and backtrace on {args.arch}")


if __name__ == "__main__":
    main()
