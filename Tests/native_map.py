#!/usr/bin/env python3
"""Test SQLite-style MAP_SHARED and archive mappings on a disposable login disk.

python3 -B Tests/native_map.py --arch amd64 --fs ufs --app BOOTX64.EFI disk.raw
"""
import argparse
import os
from pathlib import Path
import secrets
import select
import shutil
import subprocess
import sys
import tarfile
import tempfile
import time

from installed_root import ROOT, SCRUB, UFS, ZFS, boot, installer


def build(args, work):
    base, _ = installer.base_archive(args.arch, args.fetch)
    cpu = "aarch64" if args.arch == "arm64" else "x86_64"
    subprocess.run(["tar", "-xJf", base, "-C", work, "./usr/include", "./usr/lib", "./lib", "./libexec"],
                   check=True)
    probe = work / "probe"
    subprocess.run([args.clang, f"--target={cpu}-unknown-freebsd15.2", f"--sysroot={work}", "-fuse-ld=lld",
                    "-Wall", "-Werror", "-O2", "-fPIE", "-pie", Path(__file__).with_name("NativeMap.c"),
                    "-o", probe], check=True)
    return probe.read_bytes()


def stock(args, work, media, runtime, logs, token, *, prepare):
    phase = "prepare" if prepare else "verify"
    setup = UFS if args.fs == "ufs" else ZFS
    if prepare:
        setup = setup.replace("mount -o ro ", "mount -o rw ")
    script = "set -eu\n" + setup
    expected = bytearray(3 * 32768)
    expected[:4] = b"ABCD"
    expected[32768] = ord("E")
    expected[65536] = ord("F")
    expected[-1] = ord("Z")
    files = {"expected": bytes(expected)}
    folder = f"/mnt/root/map-{token}"
    if prepare:
        files["probe"] = build(args, work)
        # Run the exact same binary against stock FreeBSD before installing
        # it in the disposable image. Both must produce identical bytes.
        script += "chmod 755 /tmp/probe\n(cd /tmp && ./probe && cmp expected wal-index && test ! -e retired)\n"
        script += f"mkdir {folder}\ncp /tmp/probe {folder}/probe\nchmod 755 {folder}/probe\n"
        if args.app:
            files["loader"] = installer.application(args.app, args.arch)
            script += "cp /tmp/loader /mnt/boot/loader.efi\ncmp /tmp/loader /mnt/boot/loader.efi\n"
    else:
        script += f"cmp /tmp/expected {folder}/wal-index\ntest ! -e {folder}/retired\n"
    if args.fs == "ufs":
        script += "umount /mnt\n"
    elif prepare:
        # Like bsdinstall, issue a synchronous write so FreeBSD leaves
        # a usable intent log for the next SwiftBSD boot.
        script += f"echo ready > {folder}/ready\nfsync {folder}/ready\nzpool export zroot\n"
    else:
        script += SCRUB
    script += "echo REFERENCE-DONE\n"
    payload = work / f"{phase}.tar"
    with tarfile.open(payload, "x") as archive:
        installer.add(archive, "run.sh", script.encode("ascii"))
        for name, data in files.items():
            installer.add(archive, name, data)
    qemu, firmware, accel = runtime
    cmd = installer.reference.command(args.arch, qemu, firmware, media, payload, accel, memory_mib=3072)
    cmd += ["-drive", f"file={work / 'installed.raw'},if=virtio,format=raw"]
    installer.reference.run(args.arch, cmd, logs / f"{phase}.log")


def swiftbsd(cmd, log, fs, token):
    with log.open("xb") as output, subprocess.Popen(
            cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.STDOUT) as guest:
        deadline = time.monotonic() + 180

        def wait(marker):
            data = bytearray()
            while marker not in data:
                if time.monotonic() >= deadline or len(data) > 4 << 20:
                    raise RuntimeError(f"Timeout waiting for {marker!r}, see {log}")
                if not select.select([guest.stdout], [], [], 1)[0]:
                    continue
                chunk = os.read(guest.stdout.fileno(), 8192)
                if not chunk:
                    raise RuntimeError(f"VM stopped before {marker!r}, see {log}")
                data.extend(chunk)
                output.write(chunk)
                output.flush()
            return data

        def send(line, until=b"root@swiftbsd:~ # "):
            guest.stdin.write(line.encode("ascii") + b"\r")
            guest.stdin.flush()
            return wait(until).splitlines()

        try:
            if f"on / ({fs}, read/write)".encode() not in wait(b"login: "):
                raise RuntimeError(f"Missing writable {fs} mount, see {log}")
            send("root")
            lines = send(f"(cd /root/map-{token} && ./probe) && echo MAP-''OK")
            if b"MAP-OK" not in lines:
                raise RuntimeError(f"Shared mapping probe failed, see {log}")
            print("SwiftBSD shared mapping probe passed", flush=True)
            send("/sbin/reboot -pq", b"System halted")
            if guest.wait(timeout=20):
                raise RuntimeError(f"Shutdown failed, see {log}")
        finally:
            if guest.poll() is None:
                guest.kill()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--arch", choices=("amd64", "arm64"), required=True)
    parser.add_argument("--fs", choices=("ufs", "zfs"), required=True)
    parser.add_argument("--app", type=Path, help="replace loader.efi in the private copy only")
    parser.add_argument("--clang", default=ROOT / ".tools/swift/usr/bin/clang")
    parser.add_argument("--accel", choices=("hvf", "tcg"))
    parser.add_argument("--fetch", action="store_true")
    parser.add_argument("image", type=Path)
    args = parser.parse_args()
    source = args.image.expanduser().resolve(strict=True)
    if boot.disk_format(source) != "raw":
        raise ValueError("Expected an installed raw image")
    runtime = boot.runtime(args.arch, firmware=os.getenv("QEMU_FIRMWARE"), accel=args.accel)
    token = secrets.token_hex(4)
    logs = ROOT / ".build/installed-root" / f"{args.arch}-map-{args.fs}-{token}"
    logs.mkdir(parents=True)
    print(f"Mapping logs in {logs}", flush=True)
    cache = installer.reference.CACHE
    cache.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=cache) as temp:
        work = Path(temp)
        media = installer.reference.media(args.arch, args.fetch, work)
        disk = work / "installed.raw"
        if sys.platform == "darwin":
            subprocess.run(["cp", "-c", source, disk], check=True)
        else:
            shutil.copyfile(source, disk)
        if source.samefile(disk):
            raise ValueError("Expected an independent private copy")
        disk.chmod(0o600)
        stock(args, work, media, runtime, logs, token, prepare=True)
        qemu, firmware, accel = runtime
        cmd = boot.boot_command(args.arch, qemu, firmware, disk, accel, writable=True)
        swiftbsd(cmd, logs / "swiftbsd.log", args.fs, token)
        stock(args, work, media, runtime, logs, token, prepare=False)
    print(f"FreeBSD {args.arch} {args.fs} verified every byte after final unmap and shutdown")


if __name__ == "__main__":
    try:
        main()
    except (ValueError, OSError, RuntimeError, subprocess.SubprocessError) as error:
        sys.exit(str(error))
