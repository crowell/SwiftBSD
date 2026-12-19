#!/usr/bin/env python3
"""Check graphics VT ownership and text recovery with no serial console.

  python3 -B Tests/native_video.py --arch amd64 disk.raw
  python3 -B Tests/native_video.py --arch arm64 --accel hvf disk.raw
  python3 -B Tests/native_video.py --arch amd64 --virtio-vga --usb utm disk.raw
  python3 -B Tests/native_video.py --arch arm64 --usb xhci --pointer tablet disk.raw

Uses a private copy of a powered-off UFS login disk. A FreeBSD helper
installs one ABI probe into /root on that copy. No display window or
network device is opened. All input, including login, goes through QMP.
"""
import argparse
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tarfile
import tempfile
import time

from IntelConsole import Console
from installed_root import ROOT, UFS, boot, installer


def probe(c, absolute):
    c.type("./probe\r")
    until = time.monotonic() + 30
    while time.monotonic() < until:
        c.send("screendump", filename=str(c.shot))
        fmt, size, high, data = c.shot.read_bytes().split(b"\n", 3)
        width, height = map(int, size.split())
        if (fmt, high, len(data)) != (b"P6", b"255", width * height * 3):
            raise RuntimeError("Invalid QMP screenshot")
        if data == bytes.fromhex("1278ae") * (width * height):
            break
        time.sleep(.1)
    else:
        raise RuntimeError(f"Expected the mapped scanout color, got\n{c.screen()}")
    print(f"Correct VT pixels across {width}x{height}", flush=True)
    c.key("a")
    if absolute:
        c.click(587, 367)
    else:
        for down in (True, False):
            events = [dict(type="rel", data=dict(axis="x", value=18)),
                      dict(type="btn", data=dict(button="left", down=down))]
            c.send("input-send-event", events=events)
            time.sleep(.1)
    c.expect("NATIVE-VIDEO-PASS", 45)


def exercise(c, arm, *, usb=None, pointer="both", mixed=False):
    c.expect("login:", 240)
    c.type("root\r")
    c.expect("root@swiftbsd:~ #", 35)
    devices = c.send("query-mice")
    print("Devices", devices, flush=True)
    if usb or mixed:
        # Route each test to the chosen device. An ignored pointer must
        # never pass via another one, including the PS/2 fallback.
        expected = (2 if pointer == "both" else 1) + int(mixed)
        if len(devices) != expected:
            raise RuntimeError(f"Expected {expected} pointing devices, found {devices}")
        for device in devices:
            print("Exercising", device["name"], flush=True)
            c.send("human-monitor-command", **{"command-line": f"mouse_set {device['index']}"})
            if not any(d["index"] == device["index"] and d["current"] for d in c.send("query-mice")):
                raise RuntimeError("Failed to select pointer")
            probe(c, device["absolute"])
    else:
        probe(c, arm)
    c.type("echo restored\r")
    c.expect("\nrestored\n", 15)
    c.type("/sbin/reboot -pq\r")
    c.expect("System halted", 60)


def run(arch, runtime, work, disk, *, virtio_vga=False, usb=None, pointer="both"):
    arm = arch == "arm64"
    qemu, firmware, accel = runtime
    cmd = boot.boot_command(arch, qemu, firmware, disk, accel, graphics=True, writable=True, usb=usb,
                            controller="virtio" if arm else "ahci")
    cmd[cmd.index("-serial") + 1] = "none"
    if not arm:
        if not usb:
            cmd[cmd.index("-machine") + 1] = "q35,vmport=off,i8042=on"
        if virtio_vga:
            cmd[cmd.index("VGA")] = "virtio-vga"
        if virtio_vga and not usb:
            cmd += ["-device", "qemu-xhci,id=usb", "-device", "usb-tablet,bus=usb.0",
                    "-device", "usb-mouse,bus=usb.0"]
    if usb and pointer != "both":
        omit = "mouse" if pointer == "tablet" else "tablet"
        index = cmd.index(f"usb-{omit},bus=usb-bus.0")
        del cmd[index-1:index+1]
    cmd += ["-qmp", "stdio", "-snapshot", "-no-shutdown"]
    with subprocess.Popen(cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE) as guest:
        try:
            exercise(Console(guest, work, None), arm, usb=usb, pointer=pointer,
                     mixed=virtio_vga and not usb)
        finally:
            if guest.poll() is None:
                guest.kill()
    print(f"PASS {arch} graphics VT, keyboard, sysmouse and console redraw")


def prepare(args, work, disk):
    base, _ = installer.base_archive(args.arch, args.fetch)
    cpu = "aarch64" if args.arch == "arm64" else "x86_64"
    subprocess.run(["tar", "-xJf", base, "-C", work, "./usr/include", "./usr/lib", "./lib", "./libexec"],
                   check=True)
    probe = work / "probe"
    subprocess.run([args.clang, f"--target={cpu}-unknown-freebsd15.2", f"--sysroot={work}", "-fuse-ld=lld",
                    "-Wall", "-Werror", "-O2", "-fPIE", "-pie", Path(__file__).with_name("NativeVideo.c"),
                    "-o", probe], check=True)
    # A stock UFS writer need not match the architecture of the probe.
    helper = args.helper or args.arch
    qemu, fw, accel = boot.runtime(helper, firmware=os.getenv("QEMU_FIRMWARE"))
    ref = installer.reference
    media = ref.media(helper, args.fetch, work)
    archive = work / "probe.tar"
    with tarfile.open(archive, "x") as payload:
        installer.add(payload, "probe", probe.read_bytes())
        script = "set -eu\n" + UFS.replace("mount -o ro ", "mount -o nosuid,noexec ")
        script += "test -d /mnt/root && test ! -L /mnt/root || exit 1\n"
        script += "install -m 700 /tmp/probe /mnt/root/probe\n"
        if args.app:
            installer.add(payload, "app.efi", installer.application(args.app, args.arch))
            script += "test -d /mnt/boot && test ! -L /mnt/boot || exit 1\n"
            script += "install -m 644 /tmp/app.efi /mnt/boot/loader.efi\n"
        script += "umount /mnt\necho REFERENCE-DONE\n"
        installer.add(payload, "run.sh", script.encode("ascii"))
    cmd = ref.command(helper, qemu, fw, media, archive, accel, memory_mib=3072)
    cmd += ["-drive", f"file={disk},format=raw,if=virtio"]
    ref.run(helper, cmd, work / "prepare.log")


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--arch", choices=("amd64", "arm64"), required=True)
    parser.add_argument("--helper", choices=("amd64", "arm64"), help="FreeBSD VM for staging the UFS test copy")
    parser.add_argument("--accel", choices=("hvf", "tcg"))
    parser.add_argument("--app", type=Path, help="replace loader.efi in the private copy only")
    parser.add_argument("--clang", default=ROOT / ".tools/swift/usr/bin/clang")
    parser.add_argument("--virtio-vga", action="store_true", help="use UTM-style virtio-vga with USB pointers")
    parser.add_argument("--usb", choices=("utm", "xhci"),
                        help="USB-only keyboard and pointers, no PS/2 or VirtIO input")
    parser.add_argument("--pointer", choices=("tablet", "mouse", "both"), default="both",
                        help="USB pointing devices to attach and test (default both)")
    parser.add_argument("--fetch", action="store_true")
    parser.add_argument("image", type=Path)
    args = parser.parse_args()
    if args.pointer != "both" and not args.usb:
        parser.error("--pointer requires --usb")
    if args.virtio_vga and args.arch != "amd64":
        parser.error("--virtio-vga requires amd64")
    source = boot.source(args.image)
    boot.standalone(source, "raw")
    runtime = boot.runtime(args.arch, firmware=os.getenv("QEMU_FIRMWARE"), accel=args.accel)
    with tempfile.TemporaryDirectory() as tmp:
        work = Path(tmp).resolve()
        disk = work / "installed.raw"
        if sys.platform == "darwin":
            subprocess.run(["cp", "-c", source, disk], check=True)
        else:
            shutil.copyfile(source, disk)
        if source.samefile(disk):
            raise ValueError("Expected a private disk")
        disk.chmod(0o600)
        prepare(args, work, disk)
        run(args.arch, runtime, work, disk, virtio_vga=args.virtio_vga, usb=args.usb, pointer=args.pointer)


if __name__ == "__main__":
    main()
