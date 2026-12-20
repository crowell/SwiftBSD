#!/usr/bin/env python3
"""Boot a private installed SwiftBSD root with HID and disposable USB disks."""
import argparse
import os
from pathlib import Path
import subprocess
import tempfile
import time

import Display
from native_pread import ROOT, boot, clone


def run(args, work):
    disk = work / "root.raw"
    clone(args.disk.resolve(strict=True), disk)
    qemu, firmware, accel = boot.runtime(args.arch, firmware=os.getenv("QEMU_FIRMWARE"),
                                          accel=args.accel)
    cmd = boot.boot_command(args.arch, qemu, firmware, disk, accel, writable=True,
                            graphics=True, usb="xhci", cpus=4)
    image = work / "stick.raw"
    mbr = bytearray(512)
    mbr[510:] = b"\x55\xaa"
    mbr[450] = 12
    mbr[454:458] = (2048).to_bytes(4, "little")
    mbr[458:462] = (6144).to_bytes(4, "little")
    with image.open("xb") as drive:
        drive.write(mbr)
        drive.seek(2048 * 512)
        drive.write(b"Q" * 1024)
        drive.truncate(8192 * 512)
    # Keep the three input devices and both disks on direct xHCI ports.
    cmd[cmd.index("qemu-xhci,id=usb-bus")] += ",p2=8,p3=8"
    other = work / "boot-attached.raw"
    clone(image, other)
    cmd += ["-blockdev", f"driver=raw,node-name=stick,file.driver=file,file.filename={image}",
            "-drive", f"if=none,format=raw,id=second,file={other}",
            "-device", "usb-storage,bus=usb-bus.0,port=5,drive=second,id=bootstick"]
    log = args.log
    device = dict(driver="usb-storage", bus="usb-bus.0", port="4", drive="stick", id="stickdev")
    argv = Display.command(cmd, log)
    with subprocess.Popen(argv, stdin=subprocess.PIPE, stdout=subprocess.PIPE) as guest:
        try:
            s = Display.Session(guest, work, log)
            s.deadline = time.monotonic() + 150
            s.wait(b"login: ")
            s.type("root\r")
            prompt = b"root@swiftbsd:~ # "
            s.wait(prompt)
            def shell(line):
                start = len(s.output())
                for part in line.split("=")[:-1]:
                    s.type(part)
                    s.key("equal")
                s.type(line.split("=")[-1] + "\r")
                s.wait(prompt, start)
                result = s.output()[start:]
                print(result.decode(errors="replace"), flush=True)
                return result

            if b"da0s1" not in shell("ls /dev"):
                raise RuntimeError("boot disk missing")
            s.send("device_add", **device)
            time.sleep(0.5)
            if b"da1s1" not in shell("ls /dev"):
                raise RuntimeError("no partition")
            if b"1+0 records out" not in shell("/rescue/dd if=/dev/zero of=/dev/da1s1 bs=512 count=1"):
                raise RuntimeError("USB write")
            if b"fsync:" in shell("fsync /dev/da1s1"):
                raise RuntimeError("USB sync")
            if b"300+0 records out" not in shell("/rescue/dd if=/dev/da1s1 of=/dev/null bs=512 count=300"):
                raise RuntimeError("USB read across ring wrap")
            s.send("device_del", id="stickdev")
            time.sleep(0.5)
            listing = shell("ls /dev")
            if b"da1" in listing or b"da0s1" not in listing:
                raise RuntimeError("wrong disk withdrawn")
            s.send("device_add", **device)
            time.sleep(0.5)
            if b"da1s1" not in shell("ls /dev"):
                raise RuntimeError("no reattached partition")
            s.type("/sbin/reboot -pq\r")
            if guest.wait(timeout=30):
                raise RuntimeError("shutdown")
        finally:
            if guest.poll() is None:
                guest.kill()
                guest.wait()
    with other.open("rb") as drive:
        drive.seek(2048 * 512)
        if drive.read(1024) != b"Q" * 1024:
            raise RuntimeError("boot-attached USB disk changed")
    with image.open("rb") as drive:
        if drive.read(512) != mbr:
            raise RuntimeError("partition map changed")
        drive.seek(2048 * 512)
        if drive.read(1024) != bytes(512) + b"Q" * 512:
            raise RuntimeError("wrong USB data")
    print("Verified USB sector and neighbours", args.arch, accel)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--arch", choices=("arm64", "amd64"), required=True)
    parser.add_argument("--accel", choices=("hvf", "tcg"), required=True)
    parser.add_argument("--log", required=True, type=Path)
    parser.add_argument("disk", type=Path)
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(dir=ROOT / ".build") as d:
        run(args, Path(d))
