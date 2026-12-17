"""QEMU integration test. Exercise real input devices and inspect ramfb pixels.

Pass the graphical boot command after this script. The default uses a full
FreeBSD login, --compact the smaller interactive sh image. No listener is
opened. QMP runs over dedicated pipes and the UART is a capture file.
"""
import argparse
import json
import os
from pathlib import Path
import select
import subprocess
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

    def wait(self, expected):
        while time.monotonic() < self.deadline:
            output = self.log.read_bytes().replace(b"\r", b"")
            if b"FAIL " in output or b"Login incorrect" in output or self.guest.poll() is not None:
                raise RuntimeError("guest failure waiting for %r" % expected)
            if expected in output:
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

    def capture(self):
        self.send("screendump", filename=str(self.shot))
        header, size, maximum, data = self.shot.read_bytes().split(b"\n", 3)
        if (header, size, maximum, len(data)) != (b"P6", b"1024 768", b"255", 1024 * 768 * 3):
            raise RuntimeError("ramfb mode mismatch")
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

    def test(self, compact, screenshot):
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
        self.type("hi")
        self.pixels(411, 309, 17, 16, 0x3d3942)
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
        self.type("uname -sr\r")
        self.wait(b"\nFreeBSD 15.")
        self.pixels(51, 110, 640, 29, 0x83e5d0)
        if screenshot:
            time.sleep(0.15)
            self.capture()
            screenshot.write_bytes(self.shot.read_bytes())
        self.type("exit\r" if compact else "/sbin/reboot -pq\r")
        result = self.guest.wait(timeout=max(1, self.deadline - time.monotonic()))
        if result or b"FAIL " in self.log.read_bytes():
            raise RuntimeError(f"guest exit {result}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--compact", action="store_true")
    parser.add_argument("--capture", type=Path, help="save actual PPM framebuffer after the test commands")
    parser.add_argument("qemu", nargs=argparse.REMAINDER)
    args = parser.parse_args()
    if not args.qemu:
        parser.error("supply the complete QEMU invocation")
    with tempfile.TemporaryDirectory() as temp:
        directory = Path(temp)
        log = directory / "uart"
        log.touch()
        with subprocess.Popen(command(args.qemu, log), stdin=subprocess.PIPE,
                              stdout=subprocess.PIPE) as guest:
            try:
                Session(guest, directory, log).test(args.compact, args.capture)
            finally:
                if guest.poll() is None:
                    guest.kill()
                print(log.read_bytes()[-2000:].decode("ascii", "replace"))
    print("PASS graphical boot, keyboard, pointer, window drag, notes, shell and shutdown")


if __name__ == "__main__":
    main()
