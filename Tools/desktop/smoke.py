"""Boot a staged image in QEMU and check stock FreeBSD desktop programs."""
import argparse
from contextlib import ExitStack
import os
from pathlib import Path
import select
import shutil
import subprocess
import sys
import tempfile
import time

sys.dont_write_bytecode = True
from stage import BUILD, PROJECT, repository
sys.path.insert(0, str(PROJECT / "Tests"))
from Display import Session


# Keep version output and command status checks separate. The guest shell
# echoes the command itself, which cannot satisfy either whole-line check.
CHECKS = (
    ("bin/xfconf-query --version", b"xfconf-query "),
    ("lib/xfce4/xfconf/xfconfd --version", b"Xfconfd "),
    ("libexec/Xorg -version", b"X.Org X Server "),
    ("bin/xkbcomp -version", b"xkbcomp "),
    ("bin/dbus-daemon --version", b"D-Bus Message Bus Daemon "),
)


def command(args, directory, serial):
    arm = args.arch == "arm64"
    out = BUILD if arm else BUILD / "x86_64"
    executable = "qemu-system-aarch64" if arm else "qemu-system-x86_64"
    qemu = args.qemu or shutil.which(executable) or out / "utm-qemu"
    kernel = args.kernel or out / (("x11.elf" if arm else "X11.img") if args.x11
                                   else ("base.elf" if arm else "Full.img"))
    volume = directory / "probe.img"
    for path in (kernel, volume):
        if not path.is_file() or "," in str(path):
            raise ValueError(f"missing or unsupported path: {path}")
    flags = [qemu, "-accel", args.accel, "-smp", "1", "-m", "2G",
             "-no-reboot", "-monitor", "none", "-qmp", "stdio", "-serial", "pipe:" + str(serial)]
    if not args.hold or args.vnc is not None:
        flags += ["-display", "none"]
    if args.vnc is not None:
        flags += ["-vnc", f"127.0.0.1:{args.vnc}"]
    address = "0x80000000" if arm else "0x40000000"
    flags += ["-device", f"loader,file={volume},addr={address},force-raw=on"]
    if arm:
        if args.accel == "hvf":
            flags += ["-machine", "virt,gic-version=3", "-cpu", "host", "-kernel", kernel,
                      "-device", "virtio-rng-device"]
        else:
            flags += ["-machine", "virt,gic-version=2", "-cpu", "max", "-kernel", kernel]
    else:
        flags += ["-machine", "pc", "-cpu", "max,-avx,-fsgsbase",
                  "-drive", f"file={kernel},format=raw,if=ide,snapshot=on"]
    if not args.x11:
        return flags + ["-nic", "none"]
    flags += ["-device", "ramfb", "-netdev", "user,id=net0,restrict=on"]
    if arm:
        return flags + ["-global", "virtio-mmio.force-legacy=true",
                        "-device", "virtio-keyboard-device", "-device", "virtio-tablet-device",
                        "-device", "virtio-net-device,netdev=net0"]
    return flags + ["-vga", "none", "-device", "virtio-net-pci,disable-modern=on,addr=0x06,netdev=net0"]


class Console:
    def __init__(self, session, reader, sender):
        self.session = session
        self.reader = reader
        self.sender = sender
        self.log = bytearray()

    def send(self, line):
        data = line.encode("ascii") + b"\n"
        if os.write(self.sender, data) != len(data):
            raise RuntimeError("short UART write")

    def until(self, text, start=0):
        while text not in self.log[start:]:
            if time.monotonic() > self.session.deadline:
                raise TimeoutError(f"waiting for {text!r}")
            if select.select([self.reader], [], [], 0.1)[0]:
                data = os.read(self.reader, 65536)
                self.log.extend(data.replace(b"\r", b""))
                if b"FAIL " in self.log or b"Fatal server error:" in self.log or len(self.log) > 1 << 20:
                    raise RuntimeError("guest error or console overflow")
            elif self.session.guest.poll() is not None:
                raise RuntimeError(f"QEMU stopped while waiting for {text!r}")

    def run(self, line, expected=b"", diagnostic=False):
        start = len(self.log)
        self.send(line)
        self.send("echo result=$?")
        self.until(b"\nresult=", start)
        self.until(b" # ", self.log.index(b"\nresult=", start))
        result = bytes(self.log[start:])
        if diagnostic:
            print(result.decode("utf-8", "replace"))
        elif b"\nresult=0\n" not in result or expected not in result:
            raise RuntimeError(f"guest command failed: {line}")
        else:
            print("PASS", line)


def graphics(console, directory, args):
    console.send("export DISPLAY=127.0.0.1:1")
    console.send("/usr/local/libexec/Xorg :1 -nolock -noreset -listen tcp -nolisten inet6 "
                 "-nolisten local -nolisten unix -logfile /tmp/Xorg.log -verbose 3 &")
    console.send("server=$!")
    console.until(b"scfb: SaveScreen done\n")
    console.run("xdpyinfo", b"1024x768 pixels")
    console.run("xsetroot -solid '#237b96'")
    console.send("xeyes -geometry 420x220+300+240 &")
    console.send("eyes=$!")
    # Inspect the actual 1024x768 Xorg scan-out. Check the root color and
    # substantial white and black regions in each half of the X client.
    until = time.monotonic() + 12
    while time.monotonic() < until:
        frame = console.session.capture()
        if frame[:3] == b"\x23\x7b\x96":
            eyes = [b"".join(frame[(y * 1024 + x) * 3:(y * 1024 + x + 210) * 3]
                             for y in range(240, 460)) for x in (300, 510)]
            if all(eye.count(b"\xff" * 3) > 10000 and eye.count(b"\x00" * 3) > 1000 for eye in eyes):
                break
        time.sleep(0.1)
    else:
        raise RuntimeError("could not verify the xeyes window and root background")
    screenshot = directory / "xeyes.ppm"
    console.session.shot.replace(screenshot)
    print("PASS Xorg framebuffer", screenshot)
    if args.diagnose:
        diagnose(console)
    if args.hold:
        if args.vnc is not None:
            print(f"VNC listening on 127.0.0.1 port {5900 + args.vnc}")
        print("Press Enter in this terminal to stop Xorg and shut down.", flush=True)
        while not select.select([sys.stdin], [], [], 0.5)[0]:
            if console.session.guest.poll() is not None:
                raise RuntimeError("guest closed while showing Xorg")
        sys.stdin.readline()
        console.session.deadline = time.monotonic() + 120
    console.run("kill $eyes")
    console.run("kill $server && wait $server", b"Server terminated successfully")


def diagnose(console):
    print("Diagnostic only, these probes can fail")
    for program in ("xfce4-session", "xfwm4", "xfce4-panel"):
        console.run(program + " --version", diagnostic=True)


def smoke(args, directory, work):
    with ExitStack() as stack:
        def fifo(suffix):
            path = work / suffix
            os.mkfifo(path, 0o600)
            fd = os.open(path, os.O_RDWR | os.O_NONBLOCK)
            stack.callback(os.close, fd)
            return fd

        reader, sender = fifo("uart.out"), fifo("uart.in")
        argv = command(args, directory, work / "uart")
        guest = stack.enter_context(subprocess.Popen(argv, stdin=subprocess.PIPE, stdout=subprocess.PIPE))
        stack.callback(guest.kill)
        session = Session(guest, work, work / "console.log")
        session.deadline = time.monotonic() + 120
        console = Console(session, reader, sender)
        try:
            console.until(b"RETURN for /bin/sh")
            console.send("")
            console.until(b" # ")
            console.send("export LD_LIBRARY_PATH=/usr/local/lib")
            console.send("export PATH=/usr/local/bin:/usr/local/libexec:/bin:/usr/bin:/sbin:/usr/sbin")
            for line, prefix in CHECKS:
                console.run("/usr/local/" + line, b"\n" + prefix)
            if args.x11:
                graphics(console, directory, args)
            elif args.diagnose:
                diagnose(console)
            console.send("/sbin/reboot -pq")
            console.until(b"System halted")
            if guest.wait(timeout=10):
                raise RuntimeError("QEMU exited with an error")
        except Exception:
            print(console.log[-3000:].decode("utf-8", "replace"), file=sys.stderr)
            raise


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("arch", choices=repository.ABI)
    parser.add_argument("--accel", choices=("tcg", "hvf"), default="tcg")
    parser.add_argument("--x11", action="store_true", help="start Xorg and verify real client pixels")
    parser.add_argument("--diagnose", action="store_true", help="also print unscored Xfce session failures")
    parser.add_argument("--hold", action="store_true", help="show X11 until Enter is pressed")
    parser.add_argument("--vnc", type=int, metavar="NUMBER", help="with --hold, use loopback-only VNC")
    parser.add_argument("--kernel", type=Path)
    parser.add_argument("--qemu")
    args = parser.parse_args()
    if args.vnc is not None and (not args.hold or not 0 <= args.vnc <= 99):
        parser.error("--vnc requires --hold and a display number between 0 and 99")
    if args.hold:
        args.x11 = True
    if args.accel == "hvf" and (args.arch != "arm64" or not args.x11):
        parser.error("HVF needs --x11 on arm64")
    directory = BUILD / "xfce" / repository.ABI[args.arch]
    if directory.resolve() != directory or not directory.is_dir():
        parser.error("run stage.py --image first in a non-symlink build tree")
    with tempfile.TemporaryDirectory(dir=directory) as work:
        smoke(args, directory, Path(work))


if __name__ == "__main__":
    main()
