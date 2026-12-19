#!/usr/bin/env python3
"""Compile, link and execute a parallel make job on a disposable ARM64 desktop kernel."""
import argparse
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

import reference
import top


def exercise(send, until, workers):
    def checked(command):
        send(command + " && echo BUILD-''OK || echo SETUP-''FAILED")
        until(b"BUILD-OK", 60)

    checked('test "$(sysctl -n hw.ncpu)" = ' + str(workers))
    checked('mkdir /data/build && cd /data/build')
    for i in range(1, 5):
        checked(f"echo 'int f{i}(void) {{ return {i}; }}' > f{i}.c")
    checked("echo 'extern int f1(void), f2(void), f3(void), f4(void); "
            "int main(void) { return f1()+f2()+f3()+f4()-10; }' > main.c")
    checked(r"printf 'all: f1.o f2.o f3.o f4.o\n\tcc main.c *.o -o check\n"
            r".c.o:\n\tcc -O2 -c $< -o $@\n' > Makefile")
    checked(f"make -j{workers} && ./check")
    # Rebuild one object and demand a different result from the linked binary.
    checked("echo 'int f2(void) { return 42; }' > f2.c && rm f2.o")
    checked(f"make -j{workers}")
    checked('./check; test "$?" = 40')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--cpus", type=int, choices=range(1, 5), default=4)
    parser.add_argument("--accel", choices=("tcg", "hvf"), default="hvf")
    args = parser.parse_args()
    qemu = shutil.which("qemu-system-aarch64")
    kernel = reference.BUILD / ("xfce-packages-hvf.elf" if args.accel == "hvf" else "xfce-packages.elf")
    image = reference.BUILD / "smp.img"
    if not qemu or not kernel.is_file() or not image.is_file():
        parser.error(f"need qemu-system-aarch64, {kernel} and {image}")
    argv = top.swift_command(True, qemu, kernel, image, args.cpus)
    argv[argv.index("-m") + 1] = "4G"
    if args.accel == "hvf":
        argv[argv.index("-machine") + 1] = "virt,gic-version=3"
        argv[argv.index("-cpu") + 1] = "host"
        argv[argv.index("-accel") + 1] = "hvf"
    log = reference.BUILD / f"smp-build-arm64-{args.accel}-{args.cpus}.log"
    with tempfile.TemporaryDirectory(dir=reference.BUILD) as tmp:
        disk = Path(tmp) / "build.raw"
        subprocess.run([sys.executable, reference.ROOT / "Tools/data-disk.py", "--desktop", disk],
                       check=True)
        argv += ["-device", "virtio-rng-device", "-drive", f"if=none,id=data,format=raw,file={disk}",
                 "-device", "virtio-blk-device,drive=data,serial=SwiftBSD-pkg3"]
        with reference.console(argv, log) as (guest, _, send, until):
            until(b"login: ", 90)
            send("root")
            until(b"root@swiftbsd:~ # ", 30)
            exercise(send, until, args.cpus)
            send("/sbin/reboot -pq")
            if guest.wait(timeout=25):
                raise RuntimeError(f"SwiftBSD shutdown failed, see {log}")
    print(f"PASS make -j{args.cpus}, link, run and incremental rebuild ({log})")


if __name__ == "__main__":
    main()
