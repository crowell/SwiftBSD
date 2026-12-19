"""Drive only a disposable QEMU target through the interactive amd64 installer."""

import os
from pathlib import Path
import select
import shutil
import subprocess
import sys
import tempfile
import time

import bsdinstall as bsd


def exercise(guest, fs, disk, *, optical=False, pc=False):
    source, target = ("cd0", "vtbd0") if optical else ("vtbd0", "vtbd1")
    if pc:
        source, target = "da0", "ada0" if fs == "ufs" else "nda0"
    output = bytearray()
    cursor = 0
    deadline = time.monotonic() + 720

    def wait(marker):
        nonlocal cursor
        step = deadline if marker == b"SWIFTBSD-INSTALL-OK" else min(deadline, time.monotonic() + 100)
        while marker not in output[cursor:]:
            if time.monotonic() >= step or len(output) > 2 << 20:
                raise RuntimeError(f"Timeout or excessive output waiting for {marker!r}")
            if not select.select([guest.stdout], [], [], 1)[0]:
                continue
            data = os.read(guest.stdout.fileno(), 8192)
            if not data:
                raise RuntimeError(f"Installer exited while waiting for {marker!r}")
            output.extend(data)
        cursor = output.index(marker, cursor) + len(marker)

    def send(line=""):
        guest.stdin.write(line.encode("ascii") + b"\r")
        guest.stdin.flush()

    def menu():
        wait(b"Console type [vt100]")
        send("vt100")
        wait(b"Install SwiftBSD with FreeBSD")
        wait(b"ive System")
        send()
        wait(f"Installer disk {source} is excluded".encode("ascii"))
        wait(f"Geom name: {target}".encode("ascii"))
        wait(b"Destination disk name (blank cancels) > ")

    def unchanged():
        # The fresh target must still be sparse after a refused choice.
        if disk.stat().st_blocks or b"Starting bsdinstall on" in output:
            raise RuntimeError("Installer wrote before confirmation")
        wait(b"Press Enter to return.")
        send()

    try:
        wait(b"Autoboot in")
        send()
        menu()
        if fs == "ufs" or pc:
            send(source)
            wait(b"Disk was not listed.")
            unchanged()
            menu()
            send(target)
            wait(b"Filesystem (ufs or zfs) > ")
            send("ufs")
            wait(f"ERASE {target} ufs > ".encode("ascii"))
            send("no")
            wait(b"Confirmation did not match.")
            unchanged()
            print(f"Installer rejected {source} and a wrong erase confirmation", flush=True)
            menu()
        send(target)
        wait(b"Filesystem (ufs or zfs) > ")
        send(fs)
        wait(f"ERASE {target} {fs} > ".encode("ascii"))
        send(f"ERASE {target} {fs}")
        wait(b"SWIFTBSD-INSTALL-OK")
        wait(b"Installation of SwiftBSD")
        wait(b"ive System")
        send()  # Reboot exits this VM because of -no-reboot.
        guest.communicate(timeout=60)
        if guest.returncode:
            raise RuntimeError("Installer VM exited abnormally")
        bsd.check_install(disk, fs, output)
    except (RuntimeError, subprocess.SubprocessError):
        print(output[-2048:].decode("utf-8", "replace"), file=sys.stderr)
        raise


def verify(media, firmware, login, *, optical=False, pc=False, systems=("ufs", "zfs")):
    qemu = shutil.which("qemu-system-x86_64")
    if not qemu:
        raise ValueError("Install qemu-system-x86_64 for the installer test")
    if any("," in str(path) for path in (media, firmware)):
        raise ValueError("QEMU drive paths cannot contain commas")
    for fs in systems:
        print(f"Checking interactive {fs.upper()} installation on a disposable QEMU disk", flush=True)
        with tempfile.TemporaryDirectory(dir=media.parent) as temp:
            disk = Path(temp) / "target.img"
            with disk.open("xb") as target:
                target.truncate(bsd.SIZE)
            argv = [qemu, "-machine", "q35", "-accel", "tcg", "-cpu", "max", "-m", "3584M",
                    "-smp", "1", "-nographic", "-monitor", "none", "-nic", "none", "-no-reboot",
                    "-vga", "none", "-device", "virtio-rng-pci",
                    "-drive", f"if=pflash,format=raw,readonly=on,file={firmware}/edk2-x86_64-code.fd",
                    "-drive", f"if=pflash,format=raw,snapshot=on,file={firmware}/edk2-i386-vars.fd"]
            # Keep the installer's RAM size for the hardware-layout
            # reboot, including Q35's PCI split below the 4 GiB mark.
            boot = argv.copy()
            boot[boot.index("-cpu") + 1] = "max,-avx,-fsgsbase"
            if pc:
                # Emulate a USB 2 flash drive on xHCI. With SuperSpeed
                # FreeBSD 15.2 times out on root reads under QEMU 11.1.
                argv.extend(["-device", "qemu-xhci,p3=0,msi=off,msix=off",
                             "-drive", f"file={media},format=raw,if=none,id=usb,snapshot=on",
                             "-device", "usb-storage,drive=usb,removable=on,bootindex=1"])
            elif optical:
                argv.extend(["-drive", f"file={media},format=raw,media=cdrom,readonly=on", "-boot", "order=d"])
            else:
                argv.extend(["-drive", f"file={media},format=raw,if=virtio,readonly=on"])
            if pc:
                controller = ("ide-hd,bus=ide.0,drive=target" if fs == "ufs"
                              else "nvme,drive=target,serial=SwiftBSD-test")
                argv.extend(["-drive", f"file={disk},format=raw,if=none,id=target", "-device", controller])
            else:
                argv.extend(["-drive", f"file={disk},format=raw,if=virtio"])
            with subprocess.Popen(argv, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                  stderr=subprocess.STDOUT) as guest:
                try:
                    exercise(guest, fs, disk, optical=optical, pc=pc)
                finally:
                    if guest.poll() is None:
                        guest.kill()
            if pc:
                boot.extend(["-drive", f"file={disk},format=raw,if=none,id=target,snapshot=on",
                             "-device", controller])
                mode = "ahci" if fs == "ufs" else "nvme"
                flag = f"--native-{mode}-login-" if login else "--native-"
                subprocess.run([sys.executable, "-B", bsd.ROOT / "Tests/boot.py", flag + fs, *boot], check=True)
            else:
                bsd.boot("amd64", fs, qemu, firmware, disk, "tcg", login=login)
                if login:
                    # Boot the freshly installed image through both UTM
                    # console layouts. Each test uses a private snapshot,
                    # no COM1 and a real keyboard-driven root login.
                    console = [sys.executable, "-B", bsd.ROOT / "Tests/IntelConsole.py", disk,
                               "--verify-root", fs, "--qemu", qemu,
                               "--code", firmware / "edk2-x86_64-code.fd",
                               "--variables", firmware / "edk2-i386-vars.fd", "--format", "raw"]
                    subprocess.run([*console, "--utm-sata", "--verify-x11"], check=True)
                    if optical:
                        subprocess.run([*console, "--utm-sata", "--usb"], check=True)
                        subprocess.run([*console, "--utm", "--verify-x11"], check=True)
