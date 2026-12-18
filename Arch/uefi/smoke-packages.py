"""Boot a read-only EFI system disk and start FreeBSD Xorg and Xfce."""
from contextlib import ExitStack
import argparse
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "Tools" / "desktop"))
from smoke import Console, Session, start_xorg
from session import prepare, launch, open_desktop_apps


def command(args, work):
    disk = work / "data.raw"
    if any("," in str(path) for path in (args.image, args.code, args.variables, work)):
        raise ValueError("QEMU drive paths cannot contain commas")
    subprocess.run([sys.executable, ROOT / "Tools/data-disk.py", "--desktop", "--size-gib", "4", disk],
                   check=True)
    return [args.qemu, "-machine", "pc,max-ram-below-4g=3G", "-nodefaults", "-cpu", "max,-avx,-fsgsbase",
            "-accel", "tcg", "-m", "6G", "-smp", "1", "-display", "none", "-monitor", "none",
            "-qmp", "stdio", "-serial", "pipe:" + str(work / "uart"), "-no-reboot",
            "-drive", f"if=pflash,unit=0,format=raw,readonly=on,file={args.code}",
            "-drive", f"if=pflash,unit=1,format={args.format},snapshot=on,file={args.variables}",
            "-drive", f"if=none,id=boot,format=raw,readonly=on,file={args.image}",
            "-device", "virtio-blk-pci,drive=boot,bootindex=1,addr=0x07",
            "-drive", f"if=none,id=storage,format=raw,file={disk}",
            "-device", "virtio-blk-pci,disable-modern=on,addr=0x05,drive=storage,serial=SwiftBSD-pkg3",
            "-netdev", "user,id=net0,restrict=on",
            "-device", "virtio-net-pci,disable-modern=on,addr=0x06,netdev=net0", "-device", "ramfb"]


def smoke(args):
    with ExitStack() as stack:
        work = Path(stack.enter_context(tempfile.TemporaryDirectory(dir=ROOT / ".build/uefi")))

        def fifo(name):
            path = work / name
            os.mkfifo(path, 0o600)
            fd = os.open(path, os.O_RDWR | os.O_NONBLOCK)
            stack.callback(os.close, fd)
            return fd

        reader, sender = fifo("uart.out"), fifo("uart.in")
        argv = command(args, work)
        start = time.monotonic()
        guest = stack.enter_context(subprocess.Popen(argv, stdin=subprocess.PIPE, stdout=subprocess.PIPE))
        stack.callback(guest.kill)
        session = Session(guest, work, work / "console.log")
        console = Console(session, reader, sender, start)
        try:
            console.until(b"login: ")
            print(f"UEFI login after {time.monotonic() - start:.2f} s")
            for line in (b"SwiftBSD: UEFI x64", b"FreeBSD base mounted read-only",
                         b"Mounted /data on virtio-blk", b"IPv4 online", b"Mounting late filesystems:"):
                if line not in console.log:
                    raise RuntimeError(f"missing boot marker {line!r}")
            console.send("root")
            console.until(b"root@swiftbsd:~ # ")
            console.run("test -s /var/run/os-release && test -s /etc/motd && test -s /var/msgs/bounds")
            console.run("echo swiftbsd-ok >/data/test && sync && cat /data/test", b"\nswiftbsd-ok\n")
            console.run("/usr/local/bin/pkg -v")
            console.send("export LD_LIBRARY_PATH=/usr/local/lib")
            console.send("export PATH=/usr/local/bin:/usr/local/libexec:/bin:/usr/bin:/sbin:/usr/sbin")
            prepare(console, persistent=True)
            start_xorg(console)
            launch(console, work)
            open_desktop_apps(console, work)
            console.run("sync")
            console.send("/sbin/reboot -pq")
            console.until(b"System halted")
            if guest.wait(timeout=10):
                raise RuntimeError("QEMU exited with an error")
            print("PASS UEFI package disk, FreeBSD login and Xfce")
        except Exception:
            print(console.log[-3000:].decode("utf-8", "replace"), file=sys.stderr)
            raise


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--qemu", default="qemu-system-x86_64")
    parser.add_argument("--image", type=Path, required=True)
    parser.add_argument("--code", type=Path, required=True)
    parser.add_argument("--variables", type=Path, required=True)
    parser.add_argument("--format", choices=("raw", "qcow2"), required=True)
    smoke(parser.parse_args())
