"""QEMU integration test. Exercise real input devices and inspect ramfb pixels.

Pass the graphical boot command after this script. The default uses a full
FreeBSD login, --compact the smaller interactive sh image. No listener is
opened. QMP runs over dedicated pipes and the UART is a capture file.
For --persistence supply file=@DISK@ in the drive declaration. Both cold
boots then use a private disposable volume. Optionally separate the two
QEMU commands with --amd64 to test cross-architecture storage.
"""
import argparse
import json
import os
from pathlib import Path
import select
import subprocess
import sys
import tempfile
import time


def command(argv, log):
    args = []
    it = iter(argv)
    for arg in it:
        if arg in ("-monitor", "-serial", "-vnc", "-display"):
            next(it)
        elif arg != "-nographic":
            args.append(arg)
    return args + ["-display", "none", "-qmp", "stdio", "-serial", "file:" + str(log)]


class Session:
    def __init__(self, guest, directory, log):
        self.guest = guest
        self.log = log
        self.shot = directory / "screen.ppm"
        self.deadline = time.monotonic() + 750
        self.guest_stream = b""
        if "QMP" not in self.message():
            raise RuntimeError("missing QMP greeting")
        self.send("qmp_capabilities")

    def message(self):
        while b"\n" not in self.guest_stream:
            limit = min(15, self.deadline - time.monotonic())
            if limit <= 0 or not select.select([self.guest.stdout], [], [], limit)[0]:
                raise TimeoutError("QMP response timed out")
            block = os.read(self.guest.stdout.fileno(), 4096)
            if not block:
                raise RuntimeError("QEMU closed QMP")
            self.guest_stream += block
        message, self.guest_stream = self.guest_stream.split(b"\n", 1)
        return json.loads(message)

    def send(self, name, **arguments):
        self.guest.stdin.write(json.dumps(dict(execute=name, arguments=arguments)).encode() + b"\n")
        self.guest.stdin.flush()
        while True:
            message = self.message()
            if "event" not in message:
                if "error" in message:
                    raise RuntimeError(message)
                return message["return"]

    def output(self):
        return self.log.read_bytes().replace(b"\r", b"")

    def wait(self, expected, after=0):
        while time.monotonic() < self.deadline:
            output = self.output()
            if b"FAIL " in output or b"Login incorrect" in output or self.guest.poll() is not None:
                raise RuntimeError("guest failure waiting for %r" % expected)
            if expected in output[after:]:
                print("UART observed", expected, flush=True)
                return
            time.sleep(0.04)
        raise TimeoutError(expected)

    def key(self, code):
        self.send("send-key", **{"keys": [dict(type="qcode", data=code)], "hold-time": 12})
        time.sleep(0.05)

    def type(self, text):
        names = {" ": "spc", "\r": "ret", "/": "slash", "-": "minus", ".": "dot"}
        for char in text:
            self.key(names.get(char, char))

    def pointer(self, x, y, down):
        events = [
            dict(type="abs", data=dict(axis="x", value=x * 32)),
            dict(type="abs", data=dict(axis="y", value=y * 32768 // 768)),
            dict(type="btn", data=dict(button="left", down=down)),
        ]
        self.send("input-send-event", events=events)
        time.sleep(0.075)

    def click(self, x, y):
        self.pointer(x, y, True)
        self.pointer(x, y, False)

    def frame(self):
        self.send("screendump", filename=str(self.shot))
        header, size, maximum, data = self.shot.read_bytes().split(b"\n", 3)
        width, height = map(int, size.split())
        # QEMU's PPM writer emits Pixman's four-byte-aligned row stride.
        # Older builds may omit this padding. Return packed RGB either way.
        row = width * 3
        stride = (row + 3) & ~3
        if header != b"P6" or maximum != b"255" or width < 1 or height < 1:
            raise RuntimeError("malformed QEMU screen capture")
        if len(data) != row * height:
            if len(data) != stride * height:
                raise RuntimeError("malformed QEMU screen capture length")
            data = b"".join(data[i:i + row] for i in range(0, len(data), stride))
        return width, height, data

    def capture(self):
        width, height, data = self.frame()
        if (width, height) != (1024, 768):
            raise RuntimeError("expected 1024x768 scanout")
        return data

    def pixels(self, x, y, w, h, color, present=True):
        needle = color.to_bytes(3, "big")
        until = time.monotonic() + 10
        while time.monotonic() < until:
            data = self.capture()
            found = any(data[at:at + 3] == needle for row in range(y, y + h)
                        for at in range((row * 1024 + x) * 3, (row * 1024 + x + w) * 3, 3))
            if found == present:
                return
            time.sleep(0.06)
        raise RuntimeError(f"unexpected pixels at {x},{y} (expected {color:#08x} present={present})")

    def test(self, compact, screenshot, note=None):
        self.wait(b"Desktop 1024x768 online")
        if compact:
            self.wait(b"$ ")
        else:
            self.wait(b"login: ")
            self.type("root\r")
            self.wait(b"root@swiftbsd:~ # ")
        if not any(m["absolute"] and m["current"] for m in self.send("query-mice")):
            raise RuntimeError("no absolute pointer")
        self.pixels(60, 157, 640, 384, 0xe2edf8)
        self.click(441, 709)  # Raise Notes, type privately and drag it.
        self.pixels(478, 358, 1, 1, 0xfff6db)
        if note:
            self.pixels(680, 265, 1, 1, 0xffd186)
        if note != "load":
            self.type("hi")
        self.pixels(411, 309, 17, 16, 0x3d3942)
        if note == "save":
            self.type(" desktop\r")
            self.click(706, 275)
            self.pixels(485, 268, 158, 18, 0x86eed5)
        self.pointer(489, 275, True)
        self.pointer(320, 184, True)
        self.pointer(320, 184, False)
        self.pixels(275, 242, 1, 1, 0xfff6db)
        self.pixels(242, 217, 19, 18, 0x3d3942)
        self.click(602, 184)  # Minimize the moved window.
        self.pixels(275, 242, 1, 1, 0xfff6db, present=False)
        self.key("f1")
        self.type("echo graphical\r")
        self.wait(b"\ngraphical\n")
        if b"hi" + b"echo graphical" in self.log.read_bytes():
            raise RuntimeError("notes leaked to terminal")
        if note:
            self.type("cat /data/notes.txt\r")
            self.wait(b"\nhi desktop\n")
        before = len(self.output())
        self.type("uname -sr\r")
        self.wait(b"\nFreeBSD 15.2-RELEASE\n", after=before)
        self.wait(b"$ " if compact else b"root@swiftbsd:~ # ", after=before)
        self.pixels(51, 110, 640, 29, 0x83e5d0)
        if not compact and b"IPv4 online" in self.output():
            for cmd, expected in [
                ("ifconfig vtnet0", b"inet 10.0.2.15"),
                ("df -h /data", b"/dev/vtbd0"),
                ("/rescue/ping -4 -n -c 1 10.0.2.2", b"1 packets received"),
            ]:
                before = len(self.output())
                self.type(cmd + "\r")
                self.wait(expected, after=before)
                self.wait(b"root@swiftbsd:~ # ", after=before)
        if screenshot:
            time.sleep(0.25)
            self.capture()
            screenshot.write_bytes(self.shot.read_bytes())
        self.type("exit\r" if compact else "/sbin/reboot -pq\r")
        result = self.guest.wait(timeout=max(1, self.deadline - time.monotonic()))
        if not compact and b"System halted" not in self.output():
            raise RuntimeError("missing poweroff acknowledgement")
        if result or b"FAIL " in self.log.read_bytes():
            raise RuntimeError(f"guest exit {result}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--compact", action="store_true")
    mode.add_argument("--persistence", action="store_true")
    parser.add_argument("--capture", type=Path, help="save actual PPM framebuffer after the test commands")
    parser.add_argument("qemu", nargs=argparse.REMAINDER)
    args = parser.parse_args()
    if not args.qemu:
        parser.error("supply the complete QEMU invocation")
    with tempfile.TemporaryDirectory() as temp:
        directory = Path(temp)
        if args.persistence:
            disk = directory / "data.raw"
            second = args.qemu
            if "--amd64" in args.qemu:
                split = args.qemu.index("--amd64")
                args.qemu, second = args.qemu[:split], args.qemu[split + 1:]
            for cmd in (args.qemu, second):
                if sum("file=@DISK@" in part.split(",") for part in cmd) != 1:
                    parser.error("persistence test requires a disposable file=@DISK@ volume")
            subprocess.run([sys.executable, "Tools/data-disk.py", disk], check=True)
            boots = [(args.qemu, "save"), (second, "load")]
        else:
            boots = [(args.qemu, None)]
        for argv, note in boots:
            log = directory / (note or "uart")
            log.touch()
            if note:
                argv = [arg.replace("@DISK@", str(disk)) for arg in argv]
            with subprocess.Popen(command(argv, log), stdin=subprocess.PIPE,
                                  stdout=subprocess.PIPE) as guest:
                try:
                    Session(guest, directory, log).test(args.compact, args.capture, note)
                finally:
                    if guest.poll() is None:
                        guest.kill()
                    print(log.read_bytes()[-2000:].decode("ascii", "replace"))
    print("PASS graphical boot, keyboard, pointer, window drag, notes, shell and shutdown")
    if args.persistence:
        print("PASS notes saved on first boot, reloaded on second boot and read by FreeBSD cat")


if __name__ == "__main__":
    main()
