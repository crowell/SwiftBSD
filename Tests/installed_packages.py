#!/usr/bin/env python3
"""Test online pkg installation on a fresh SwiftBSD console disk.

python3 -B Tests/installed_packages.py --arch amd64 disk.raw
python3 -B Tests/installed_packages.py --arch amd64 --nic e1000 disk.raw
python3 -B Tests/installed_packages.py --arch arm64 --accel hvf --bootstrap disk.qcow2
python3 -B Tests/installed_packages.py --arch arm64 --accel hvf --xorg-xfce disk.raw

Opt-in network test. QEMU discards all guest writes. The guest uses its own
resolver, CA store, trusted fingerprints and FreeBSD package configuration.
--xorg-xfce installs the quarterly desktop graph on the same root, checks
package registration and executables, and leaves X stopped. Use a fresh
32 GiB installation and allow several GiB of temporary host disk space.
"""
import argparse
import os
from pathlib import Path
import re
import select
import subprocess
import sys
import time

from installed_root import boot

PCI_NETWORK = {
    "virtio": "virtio-net-pci,disable-modern=on,addr=0x06,netdev=net0",
    "e1000": "e1000,addr=0x03,netdev=net0",
}


def command(args, disk):
    fmt = boot.disk_format(disk)
    boot.standalone(disk, fmt)
    binary, firmware, accel = boot.runtime(args.arch, args.qemu, args.firmware, args.accel)
    controller = args.controller or ("ahci" if args.arch == "amd64" else "virtio")
    argv = boot.boot_command(args.arch, binary, firmware, disk, accel, network=True,
                             writable=True, controller=controller)
    if args.nic == "e1000":
        if args.arch != "amd64":
            raise ValueError("e1000 requires an amd64 guest")
        argv[argv.index(PCI_NETWORK["virtio"])] = PCI_NETWORK["e1000"]
    # Fail closed if the launcher's disk arguments change. The kernel needs
    # writable media, but only the temporary QEMU overlay may receive writes.
    root = f"file={disk},format={fmt},if=none,id=root"
    if argv.count(root) != 1 or argv[argv.index(root) - 1] != "-drive":
        raise ValueError("Expected one installed root drive")
    argv[argv.index(root)] += ",snapshot=on"
    return argv


def desktop(run):
    output = run("pkg install -y xorg xfce", 4 * 3600)
    packages = run("pkg query '%n' xorg xfce xfce4-terminal", 300)
    if not {b"xorg", b"xfce", b"xfce4-terminal"}.issubset(packages.splitlines()):
        raise RuntimeError("Missing desktop package registration")
    if b"x11/xinit" not in run("pkg which -qo /usr/local/bin/startx", 300).splitlines():
        raise RuntimeError("Expected startx from the xinit package")
    executables = ("Xorg", "startx", "startxfce4", "xfce4-terminal")
    run(" && ".join(f"test -x /usr/local/bin/{name}" for name in executables))
    run("df -h")
    return output


def exercise(guest, arch, bootstrap, *, xorg_xfce=False):
    prompt = b"root@swiftbsd:~ # "

    def expect(marker, timeout):
        until = time.monotonic() + timeout
        data = bytearray()
        while marker not in data:
            remaining = until - time.monotonic()
            if remaining <= 0 or not select.select([guest.stdout], [], [], remaining)[0]:
                raise TimeoutError(f"Guest timed out waiting for {marker!r}")
            chunk = os.read(guest.stdout.fileno(), 8192)
            if not chunk:
                raise RuntimeError(f"QEMU exited before {marker!r}")
            sys.stdout.buffer.write(chunk)
            sys.stdout.buffer.flush()
            data.extend(chunk)
            if len(data) > (32 if xorg_xfce else 4) << 20 or b"FAIL " in data:
                raise RuntimeError(f"Excessive output or kernel failure before {marker!r}")
        return bytes(data)

    def send(line):
        guest.stdin.write(line.encode("ascii") + b"\r")
        guest.stdin.flush()

    def run(line, timeout=30):
        # Match only a separate line printed by the shell. The terminal
        # echoes the format string, including the unexpanded status.
        start = time.monotonic()
        send(line + r'''; printf '\nPKG-STATUS-%s\n' "$?"''')
        data = expect(prompt, timeout)
        statuses = [s for s in data.splitlines() if s.startswith(b"PKG-STATUS-")]
        if statuses != [b"PKG-STATUS-0"]:
            raise RuntimeError(f"{line} failed, got {statuses!r}")
        if xorg_xfce:
            print(f"\n{line} took {time.monotonic() - start:.2f}s", flush=True)
        return data

    banner = expect(b"login: ", 180)
    machine = b"ARM64" if arch == "arm64" else b"x86_64"
    if (b"SwiftBSD | " + machine + b" |" not in banner or b"IPv4 online" not in banner
            or not re.search(rb" on / \((ufs|zfs), read/write\)", banner)):
        raise RuntimeError("Missing native kernel, writable root or IPv4 boot marker")
    send("root")
    expect(prompt, 30)
    run("df -h")
    if b"bytes from 10.0.2.2:" not in run("/rescue/ping -4 -n -c 1 10.0.2.2"):
        raise RuntimeError("No reply from the QEMU gateway")
    if not re.search(rb"(?m)^([0-9]{1,3}\.){3}[0-9]{1,3}\s", run("getent hosts pkg.freebsd.org")):
        raise RuntimeError("No IPv4 address for pkg.freebsd.org")
    output = run("pkg bootstrap -y", 240)
    if (b"pkg+https://pkg.freebsd.org/" not in output.lower()
            or not re.search(rb"Verifying signature with trusted certificate .*done", output)):
        raise RuntimeError("Expected a fresh, signed FreeBSD package bootstrap over HTTPS")
    if xorg_xfce:
        abi = "aarch64" if arch == "arm64" else "amd64"
        if f"pkg+https://pkg.freebsd.org/freebsd:15:{abi}/quarterly".encode() not in output.lower():
            raise RuntimeError("Expected the FreeBSD 15 quarterly repository")
    # pkg can return success despite a failed script, a .pkgnew fallback
    # or a failed signature check in one repository. Preserve diagnostics
    # and let the guest finish so the log distinguishes these cases.
    transcripts = [output]
    if not re.search(rb"(?m)^pkg: [1-9][0-9]* packages? installed", run("pkg -N")):
        raise RuntimeError("No registered packages after bootstrap")
    if not bootstrap:
        update = run("pkg update", 3600 if xorg_xfce else 600)
        if not re.search(rb"FreeBSD(?:-ports)? repository update completed\. [1-9][0-9]* packages processed", update):
            raise RuntimeError("No FreeBSD ports catalogue was processed")
        transcripts.append(update)
        if xorg_xfce:
            transcripts.append(desktop(run))
        else:
            transcripts.append(run("pkg install -y tree", 420))
            if not re.search(rb"(?m)^tree v?[0-9]+\.", run("/usr/local/bin/tree --version")):
                raise RuntimeError("Missing tree version")
    send("/sbin/reboot -pq")
    expect(b"System halted", 90)
    if guest.wait(timeout=20):
        raise RuntimeError("QEMU shutdown failed")
    warnings = [line for data in transcripts for line in data.splitlines()
                if line.startswith((b"pkg:", b"pkg-static:", b"pw:", b"Cannot install ")) or b"Cannot fork" in line]
    if warnings:
        detail = b"\n".join(dict.fromkeys(warnings)).decode("utf-8", errors="replace")
        raise RuntimeError(f"pkg exited successfully with errors:\n{detail}")


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--arch", required=True, choices=("amd64", "arm64"))
    parser.add_argument("--accel", choices=("tcg", "hvf"), help="match the installed ARM64 kernel")
    parser.add_argument("--nic", default="virtio", choices=tuple(PCI_NETWORK))
    parser.add_argument("--controller", choices=("virtio", "ahci", "nvme"))
    parser.add_argument("--qemu")
    parser.add_argument("--firmware", type=Path, default=os.getenv("QEMU_FIRMWARE"))
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--bootstrap", action="store_true", help="stop after pkg bootstrap and pkg -N")
    mode.add_argument("--xorg-xfce", action="store_true", help="install xorg and xfce instead of tree")
    parser.add_argument("image", type=Path)
    args = parser.parse_args()
    disk = boot.source(args.image)
    original = boot.fingerprint(disk.stat())
    argv = command(args, disk)
    try:
        with subprocess.Popen(argv, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                              stderr=subprocess.STDOUT) as guest:
            try:
                exercise(guest, args.arch, args.bootstrap, xorg_xfce=args.xorg_xfce)
            finally:
                if guest.poll() is None:
                    guest.kill()
    finally:
        if boot.fingerprint(disk.stat()) != original:
            raise RuntimeError("The source image changed during the test")
    packages = "xorg and xfce" if args.xorg_xfce else "tree"
    result = "pkg bootstrap" if args.bootstrap else f"pkg bootstrap, update and {packages} installation"
    print(f"PASS {args.arch} {result} in a disposable snapshot ({args.nic})")


if __name__ == "__main__":
    try:
        main()
    except (ValueError, OSError, RuntimeError, subprocess.SubprocessError) as error:
        sys.exit(str(error))
