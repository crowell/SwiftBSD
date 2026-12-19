#!/usr/bin/env python3
"""Test FreeBSD service account creation and persistence on a fresh console.

python3 -B Tests/installed_accounts.py --arch amd64 --reference ufs --fetch disk.raw
python3 -B Tests/installed_accounts.py --arch arm64 --accel hvf disk.qcow2

Two offline QEMU boots share a private copy. Neither attaches the source.
Optionally run the shell checks first under stock FreeBSD on a snapshot
of that copy, using the same installed userland and account tools.
"""
import argparse
import os
from pathlib import Path
import re
import select
import subprocess
import sys
import tarfile
import tempfile
import time

from installed_root import UFS, ZFS, boot, installer


def accounts(check, cold):
    services = (("messagebus", 556), ("pkgsvc", 64542))
    for index, (name, number) in enumerate(services):
        group = f"pw groupadd {name} -g {number}"
        user = f"pw useradd {name} -u {number} -g {name} -d /nonexistent -s /usr/sbin/nologin"
        if not cold:
            check(f"getent group {name}", status=2)
            check(f"getent passwd {name}", status=2)
            # Keep the base file and the first disk version open across
            # atomic replacement, as a concurrent reader could do.
            check(f"exec {7 + index}</etc/group")
            check(group)
            check(user)
            check(f"pw usermod {name} -c 'Package service'")
        else:
            # FreeBSD pw returns EX_DATAERR for existing names.
            check(group, status=65)
            check(user, status=65)

    if not cold:
        # Include wheel so an empty or unreadable retained fd cannot pass.
        read = "awk -F: '/^(wheel|messagebus|pkgsvc):/ {print $1}'"
        check(read + " <&7", [b"wheel"])
        check(read + " <&8", [b"wheel", b"messagebus"])
        check("exec 7<&- 8<&-")

    for name, number in services:
        check(f"getent group {name} {number}", [f"{name}:*:{number}".encode()] * 2)
        record = f"{name}:*:{number}:{number}:Package service:/nonexistent:/usr/sbin/nologin"
        # Root resolves spwd.db. The nobody lookup also verifies pwd.db.
        check(f"getent passwd {name} {number}", [record.encode()] * 2)
        check(f"chroot -u nobody / /usr/bin/getent passwd {name}", [record.encode()])
        check(f"id -u {name}", [str(number).encode()])
        check(f"id -g {name}", [str(number).encode()])
        for path in ("group", "passwd", "master.passwd"):
            check(f"grep -c '^{name}:' /etc/{path}", [b"1"])
    check("stat -f '%u:%g:%p' /etc/master.passwd /etc/spwd.db", [b"0:0:100600"] * 2)
    check("stat -f '%u:%g:%p' /etc/group /etc/passwd /etc/pwd.db", [b"0:0:100644"] * 3)


def verify(data, line, expected, status, key):
    _, begin, output = data.partition(f"\n{key}-BEGIN\n".encode())
    result, end, _ = output.partition(f"{key}-END-{status}\n".encode())
    if not begin or not end or (expected is not None and result.splitlines() != expected):
        raise RuntimeError(f"Unexpected output or exit status for {line!r}")


def reference(args, runtime, work, disk, fmt):
    """Run the same commands and compare exact results on FreeBSD GENERIC."""
    ref = installer.reference
    ref.CACHE.mkdir(parents=True, exist_ok=True)
    media = ref.media(args.arch, args.fetch, work)
    mount, unmount = (UFS.replace("mount -o ro ", "mount "), "umount /mnt") \
        if args.reference == "ufs" else (ZFS, "zpool export zroot")
    script = ["set -eu", mount, "mount -t devfs devfs /mnt/dev", "chroot /mnt /bin/sh <<'END'",
              "export PATH=/bin:/sbin:/usr/bin:/usr/sbin"]
    checks = []

    def collect(line, expected=None, status=0):
        key = f"ACCOUNT-{len(checks)}"
        script.extend([f"echo {key}-BEGIN", line, f"echo {key}-END-$?"])
        checks.append((line, expected, status, key))

    accounts(collect, False)
    accounts(collect, True)
    script.extend(["END", "umount /mnt/dev", unmount, "echo REFERENCE-DONE"])
    payload = work / "checks.tar"
    with tarfile.open(payload, "x") as archive:
        installer.add(archive, "run.sh", ("\n".join(script) + "\n").encode("ascii"))
    qemu, firmware, accel = runtime
    argv = ref.command(args.arch, qemu, firmware, media, payload, accel, memory_mib=3072)
    argv += ["-drive", f"file={disk},if=virtio,format={fmt},snapshot=on"]
    log = work / "freebsd.log"
    try:
        data = ref.run(args.arch, argv, log)
        for check in checks:
            verify(data, *check)
    except RuntimeError:
        if log.is_file():
            print(log.read_bytes()[-2000:].decode("utf-8", "replace"), file=sys.stderr)
        raise
    print(f"FreeBSD GENERIC {args.arch} passed {len(checks)} checks on a snapshot", flush=True)


def exercise(guest, arch, *, cold):
    def expect(marker, timeout=45):
        end = time.monotonic() + timeout
        reply = bytearray()
        while marker not in reply:
            wait = end - time.monotonic()
            if wait <= 0 or not select.select([guest.stdout], [], [], wait)[0]:
                raise TimeoutError(f"Guest did not reach {marker!r}")
            data = os.read(guest.stdout.fileno(), 8192)
            if not data:
                raise RuntimeError(f"Guest stopped before {marker!r}")
            sys.stdout.buffer.write(data)
            sys.stdout.buffer.flush()
            reply.extend(data)
            if len(reply) > 2 << 20 or b"FAIL " in reply:
                raise RuntimeError("Guest failure or excessive output")
        return bytes(reply).replace(b"\r", b"")

    def send(line, until=b"root@swiftbsd:~ # "):
        guest.stdin.write(line.encode("ascii") + b"\r")
        guest.stdin.flush()
        return expect(until)

    def check(line, expected=None, status=0):
        # Match only lines bracketed by guest output, excluding terminal echo.
        data = send("echo ACCOUNT-''BEGIN; " + line + "; echo ACCOUNT-''END-$?")
        verify(data, line, expected, status, "ACCOUNT")

    started = time.monotonic()
    banner = expect(b"login: ", 180)
    machine = b"ARM64" if arch == "arm64" else b"x86_64"
    if (b"SwiftBSD | " + machine + b" |" not in banner or
            not re.search(rb" on / \((ufs|zfs), read/write\)", banner)):
        raise RuntimeError("Expected SwiftBSD console with a writable native root")
    send("root")
    elapsed = time.monotonic() - started
    accounts(check, cold)
    # The installed console accepts account updates through atomic
    # replacement only. These policy checks are specific to SwiftBSD.
    check("test ! -e /root/passwd-link")
    check("/bin/ln /etc/passwd /root/passwd-link", status=1)
    check("test ! -e /root/passwd-link")
    check("/bin/chmod 0644 /etc/master.passwd", status=1)
    check("test ! -e /etc/.swiftbsd-pw")
    # Only the matching sibling, type, link count and permissions can
    # publish an account. Failed replacements must leave the source too.
    check("test ! -e /etc/group.PwTest && test ! -e /etc/pw.PwTest")
    check("echo invalid > /etc/pw.PwTest && chmod 0600 /etc/pw.PwTest")
    check("mv -f /etc/pw.PwTest /etc/group", status=1)
    check("test -f /etc/pw.PwTest && chmod 0644 /etc/pw.PwTest")
    check("mv -f /etc/pw.PwTest /etc/master.passwd", status=1)
    check("test -f /etc/pw.PwTest && rm /etc/pw.PwTest")
    check("echo invalid > /etc/group.PwTest && ln /etc/group.PwTest /root/passwd-link")
    check("mv -f /etc/group.PwTest /etc/group", status=1)
    check("test -f /etc/group.PwTest && rm /root/passwd-link /etc/group.PwTest")
    check("getent group messagebus", [b"messagebus:*:556"])
    check("stat -f '%u:%g:%p' /etc/master.passwd", [b"0:0:100600"])
    send("/sbin/reboot -pq", b"System halted")
    if guest.wait(timeout=20):
        raise RuntimeError("QEMU shutdown failed")
    print(f"{'Cold read' if cold else 'Account creation'} passed, login in {elapsed:.2f}s", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--arch", required=True, choices=("amd64", "arm64"))
    parser.add_argument("--accel", choices=("tcg", "hvf"), help="match the installed ARM64 kernel")
    parser.add_argument("--controller", choices=("virtio", "ahci", "nvme"))
    parser.add_argument("--reference", choices=("ufs", "zfs"), help="also check against stock FreeBSD")
    parser.add_argument("--fetch", action="store_true", help="allow downloading missing pinned reference media")
    parser.add_argument("--qemu")
    parser.add_argument("--firmware", type=Path, default=os.getenv("QEMU_FIRMWARE"))
    parser.add_argument("image", type=Path)
    args = parser.parse_args()
    image = boot.source(args.image)
    controller = args.controller or ("ahci" if args.arch == "amd64" else "virtio")
    runtime = boot.runtime(args.arch, args.qemu, args.firmware, args.accel)
    fmt = boot.image_format(image)
    with tempfile.TemporaryDirectory() as tmp:
        work = Path(tmp).resolve()
        disk = work / f"installed.{fmt}"
        original = boot.stage(image, disk)
        boot.standalone(disk, fmt)
        qemu, firmware, accel = runtime
        argv = boot.boot_command(args.arch, qemu, firmware, disk, accel, writable=True, controller=controller)
        if args.reference:
            reference(args, runtime, work, disk, fmt)
        for cold in (False, True):
            with subprocess.Popen(argv, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                  stderr=subprocess.STDOUT) as guest:
                try:
                    exercise(guest, args.arch, cold=cold)
                finally:
                    if guest.poll() is None:
                        guest.kill()
        if boot.fingerprint(image.stat()) != original:
            raise RuntimeError("The source image changed during the test")
    print(f"PASS {args.arch} messagebus account creation and cold reboot ({controller})")


if __name__ == "__main__":
    try:
        main()
    except (ValueError, OSError, RuntimeError, subprocess.SubprocessError) as error:
        sys.exit(str(error))
