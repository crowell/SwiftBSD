"""Exercise a physical-style UEFI console through QMP, with COM1 absent.

Example: python3 -B Tests/IntelConsole.py .build/uefi/SwiftBSD.img
Use --login for Multi.img. No serial stream or guest memory is inspected.
For an installed UTM guest, use --utm-sata --verify-root zfs disk.raw
or --utm-sata --verify-root ufs disk.raw. Writes go to a temporary snapshot.
Add --usb to disable PS/2 and use UTM's USB keyboard and pointing devices.
For fresh installations use --utm --verify-root ufs with the same USB
devices and VirtIO disk as the current bsdinstall template.
"""
import argparse
import hashlib
import os
from pathlib import Path
import re
import subprocess
import tempfile
import time

from Display import Session


def glyphs():
    font = Path(__file__).resolve().parents[1] / "Kernel" / "DisplayFont.swift"
    words = re.findall(r"0x([0-9A-Fa-f]{16})", font.read_text())
    if len(words) != 190:
        raise ValueError("expected two Spleen words per printable ASCII character")
    return {f"{int(words[i] + words[i+1], 16):0128b}".encode(): chr(i // 2 + 32)
            for i in range(0, len(words), 2)}


class Console(Session):
    alphabet = glyphs()

    def screen(self):
        self.send("screendump", filename=str(self.shot))
        header, size, maximum, data = self.shot.read_bytes().split(b"\n", 3)
        width, height = map(int, size.split())
        if (header, maximum, len(data)) != (b"P6", b"255", width * height * 3):
            raise RuntimeError("invalid QEMU screendump")
        scale = min(width // 640, height // 384)
        if not scale:
            return ""
        # Sample the green component once per logical pixel. Black is
        # background for both BGR and RGB modes. Compare exact glyphs.
        step = 3 * scale
        start = (width * ((height - 384 * scale) // 2) + (width - 640 * scale) // 2) * 3 + 1
        rows = []
        for _ in range(24):
            band = []
            for _ in range(16):
                line = data[start:start + step * 640:step]
                band.append(line.translate(b"0" + b"1" * 255))
                start += step * width
            rows.append("".join(self.alphabet.get(b"".join(line[x:x + 8] for line in band), "?")
                                for x in range(0, 640, 8)).rstrip())
        return "\n".join(rows)

    def expect(self, marker, timeout):
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            screen = self.screen()
            if "FAIL " in screen:
                raise RuntimeError(screen)
            if marker in screen:
                print("Screen showed", repr(marker), flush=True)
                return
            time.sleep(0.25)
        raise TimeoutError(f"Waiting for {marker!r}\n{screen}")

    def exercise(self, login, capture, native, verify_root=None, verify_x11=False):
        if login:
            self.expect("login:", 600)
            self.type("root\r")
            self.expect("root@swiftbsd:~ #", 30)
        else:
            self.expect("FreeBSD shell", 90)
            self.expect("$ ", 10)
        self.type("/usr/bin/uname -sr\r")
        self.expect("FreeBSD 15.2-RELEASE", 15)
        if native:
            self.type("/bin/cat /etc/hostname\r")
            self.expect("\nswiftbsd-native\n", 10)
        if verify_x11:
            defaults = Path(__file__).resolve().parents[1] / "Tools/desktop/native"
            for leaf in (".xinitrc", ".xserverrc", ".xorg.conf"):
                self.type(f"/sbin/sha256 -q /root/{leaf}\r")
                self.expect(hashlib.sha256((defaults / leaf).read_bytes()).hexdigest(), 30)
        if verify_root:
            self.type("/sbin/mount\r")
            self.expect(verify_root + " on / (", 10)
            # The test drive is a QEMU snapshot. Copy a real installed file
            # and require its name on a separate line from the echoed input.
            self.type("cp /etc/hostname /root/pc-storage-check\r")
            self.type("sync\r")
            self.type("ls -1 /root/pc-storage-check\r")
            self.expect("\n/root/pc-storage-check\n", 20)
            self.type("rm /root/pc-storage-check\r")
        self.type("echo checkx")
        self.key("backspace")
        self.type("ed\r")
        self.expect("\nchecked\n", 10)
        if capture:
            capture.write_bytes(self.shot.read_bytes())
        if login:
            self.type("/sbin/reboot -pq\r")
            self.expect("System halted", 60)
        else:
            self.type("exit 0\r")
            self.expect("exit 0\nexit=0x0", 10)


def main():
    firmware = "/Applications/UTM.app/Contents/Resources/qemu"
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("image", type=Path)
    parser.add_argument("--login", action="store_true")
    parser.add_argument("--capture", type=Path)
    parser.add_argument("--native", action="store_true")
    parser.add_argument("--verify-root", choices=("ufs", "zfs"),
                        help="check mount and writes on an installed AHCI or NVMe disk")
    profile = parser.add_mutually_exclusive_group()
    profile.add_argument("--utm", action="store_true", help="use the bsdinstall UTM machine settings")
    profile.add_argument("--utm-sata", action="store_true",
                         help="UTM Skylake guest with virtio-vga and a disk on SATA port 1 "
                              "(implies --login --native --bus sata)")
    parser.add_argument("--usb", action="store_true", help="test --utm-sata with USB input only")
    parser.add_argument("--verify-x11", action="store_true", help="check installed X11 defaults against this tree")
    parser.add_argument("--bus", choices=("virtio", "nvme", "sata"))
    parser.add_argument("--qemu", default=os.getenv("QEMU_X86", "qemu-system-x86_64"))
    parser.add_argument("--code", default=os.getenv("OVMF_CODE", firmware + "/edk2-x86_64-code.fd"))
    parser.add_argument("--variables", default=os.getenv("OVMF_VARS", firmware + "/edk2-i386-vars.fd"))
    parser.add_argument("--format", default=os.getenv("OVMF_VARS_FORMAT"))
    args = parser.parse_args()
    if args.usb and not (args.utm or args.utm_sata):
        parser.error("--usb requires --utm or --utm-sata")
    if args.verify_x11 and not (args.utm or args.utm_sata or args.login):
        parser.error("--verify-x11 requires --login, --utm or --utm-sata")
    if args.utm:
        if args.bus and args.bus != "virtio":
            parser.error("--utm requires a VirtIO disk")
        args.login = args.native = args.usb = True
        args.bus = "virtio"
    elif args.utm_sata:
        if args.bus and args.bus != "sata":
            parser.error("--utm-sata requires a SATA disk")
        args.bus = "sata"
        args.login = args.native = True
    elif not args.bus:
        args.bus = "virtio"
    source = None
    if args.verify_root:
        if not (args.login and args.native and (args.utm or args.bus in ("sata", "nvme"))):
            parser.error("--verify-root requires --utm or a native SATA or NVMe login")
        ufs = {"virtio": "/dev/vtbd0p2", "sata": "/dev/ada0p2", "nvme": "/dev/nda0p2"}[args.bus]
        source = ufs if args.verify_root == "ufs" else "zroot/ROOT/default"
    fmt = args.format or ("qcow2" if args.variables.startswith(firmware) else "raw")
    cpu = "Broadwell-noTSX,-hypervisor,-avx,-fsgsbase,-pcid,-tsc-deadline,-invpcid"
    machine, ram = "q35", "2560M" if args.login else "1G"
    video = "VGA"
    if args.utm:
        machine, cpu, ram = "q35,vmport=off,i8042=off", "max,-avx,-fsgsbase", "3584M"
    elif args.utm_sata:
        machine = "q35,vmport=off,i8042=" + ("off" if args.usb else "on") + ",hpet=off"
        cpu, ram, video = "Skylake-Client", "4096M", "virtio-vga"
    argv = [args.qemu, "-machine", machine, "-nodefaults", "-cpu", cpu, "-accel", "tcg",
            "-m", ram, "-smp", "1", "-display", "none",
            "-device", video, "-serial", "none", "-monitor", "none", "-qmp", "stdio",
            "-nic", "none", "-no-reboot",
            "-drive", "if=pflash,unit=0,format=raw,readonly=on,file=" + args.code,
            "-drive", f"if=pflash,unit=1,format={fmt},snapshot=on,file={args.variables}"]
    if args.utm or args.utm_sata:
        # QEMU honors the virtual power-off port when the hypervisor
        # bit is visible. Keep the final screen available for QMP.
        argv += ["-no-shutdown", "-device", "virtio-rng-pci"]
    if not args.image.is_file():
        parser.error("expected a regular disk image")
    device = {"virtio": "virtio-blk-pci", "nvme": "nvme,serial=SwiftBSD", "sata": "ide-hd,bus=ide.0"}
    if args.utm or args.utm_sata:
        # UTM's default USB controller on Q35 differs from qemu-xhci.
        # The PS/2 case omits usb-kbd so it cannot intercept keystrokes.
        argv += ["-device", "ide-cd,bus=ide.0"]
        if args.usb:
            argv += ["-usb", "-device", "usb-tablet,bus=usb-bus.0",
                     "-device", "usb-mouse,bus=usb-bus.0", "-device", "usb-kbd,bus=usb-bus.0"]
        else:
            argv += ["-device", "qemu-xhci,id=usb",
                     "-device", "usb-tablet,bus=usb.0", "-device", "usb-mouse,bus=usb.0"]
        device["sata"] = "ide-hd,bus=ide.1,bootindex=1"
        device["virtio"] = "virtio-blk-pci,disable-modern=on,addr=0x05,serial=SwiftBSD-root,bootindex=1"
    argv += ["-drive", f"if=none,id=installed,format=raw,snapshot=on,file={str(args.image).replace(',', ',,')}",
             "-device", f"{device[args.bus]},drive=installed"]
    with tempfile.TemporaryDirectory() as tmp:
        with subprocess.Popen(argv, stdin=subprocess.PIPE, stdout=subprocess.PIPE) as guest:
            try:
                Console(guest, Path(tmp), None).exercise(args.login, args.capture, args.native, source,
                                                         verify_x11=args.verify_x11)
            finally:
                if guest.poll() is None:
                    guest.kill()
    print("PASS UEFI GOP,", "USB" if args.usb else "PS/2", "keyboard and shell without COM1")


if __name__ == "__main__":
    main()
