#!/usr/bin/env python3
"""Replay a powered-off SwiftBSD ZFS image with FreeBSD and publish a renewed copy."""
import argparse
import os
from pathlib import Path
import re
import stat
import struct
import subprocess
import sys
import tarfile
import tempfile
from typing import NamedTuple

if __package__:
    from . import bsdinstall as installer
    from .boot_installed import disk_format, runtime
else:
    import bsdinstall as installer
    from boot_installed import disk_format, runtime

ROOT = Path(__file__).resolve().parents[2]
REFERENCE = installer.reference


class Pool(NamedTuple):
    start: int
    sectors: int
    guid: int
    vdev: int
    dataset: int
    txg: int
    writable: int
    remaining: int
    capacity: int


def fingerprint(info):
    return info.st_dev, info.st_ino, info.st_size, info.st_mtime_ns, info.st_ctime_ns


def source(path):
    path = path.expanduser()
    path = path.parent.resolve(strict=True) / path.name
    if Path("/dev") in path.parents or not stat.S_ISREG(path.lstat().st_mode):
        raise ValueError("Use a regular raw or standalone qcow2 file, without symlinks")
    return path


def image_format(path):
    kind = path.suffix.lower().lstrip(".")
    if kind not in ("raw", "qcow2"):
        raise ValueError("Use a .raw or .qcow2 image")
    return kind


def stage(image, private):
    # Keep the source away from both QEMU and qemu-img. Check the opened
    # regular file against the original inode and reject a changing input.
    info = image.lstat()
    if not stat.S_ISREG(info.st_mode):
        raise ValueError("Expected a regular disk image")
    original = fingerprint(info)
    flags = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK
    with os.fdopen(os.open(image, flags), "rb") as src, private.open("xb") as dst:
        info = os.fstat(src.fileno())
        if not stat.S_ISREG(info.st_mode) or fingerprint(info) != original:
            raise ValueError("The input image changed before copying")
        # Preserve large empty regions of raw desktop images.
        blank = bytes(2 << 20)
        remaining = info.st_size
        while remaining:
            data = src.read(min(remaining, len(blank)))
            if not data:
                raise ValueError("Truncated source image")
            if data == blank:
                dst.seek(len(data), os.SEEK_CUR)
            else:
                dst.write(data)
            remaining -= len(data)
        dst.truncate(info.st_size)
        if fingerprint(os.fstat(src.fileno())) != original:
            raise ValueError("Power off the guest before checkpointing its disk")
    return original


def standalone(path, expected):
    # disk_format checks backing offsets and the external-data bit before
    # any image-driver call. Also reject external-data extensions even when
    # a malformed header failed to declare the incompatible feature.
    if disk_format(path) != expected:
        raise ValueError("Image contents and filename extension disagree")
    if expected == "raw":
        return
    with path.open("rb") as file:
        head = file.read(104)
        version = struct.unpack_from(">I", head, 4)[0]
        shift = struct.unpack_from(">I", head, 20)[0]
        offset = 72 if version == 2 else struct.unpack_from(">I", head, 100)[0]
        if not 9 <= shift <= 21 or offset < (72 if version == 2 else 104) or offset % 8:
            raise ValueError("Invalid qcow2 header")
        while offset <= (1 << shift) - 8:
            file.seek(offset)
            extension = file.read(8)
            if len(extension) != 8:
                break
            magic, size = struct.unpack(">II", extension)
            if magic == 0:
                return
            if magic == 0x44415441:
                raise ValueError("External qcow2 data files are not supported")
            offset += 8 + ((size + 7) & ~7)
    raise ValueError("Incomplete qcow2 header extensions")


def build_probe(work):
    tool = work / "inspect"
    subprocess.run([os.environ.get("HOST_SWIFTC", "swiftc"), "-O", "-swift-version", "6",
                    "-strict-memory-safety", "-warnings-as-errors", "-parse-as-library",
                    "-DNATIVE_DISK", "-module-cache-path", work / "cache",
                    ROOT / "Kernel/NativeGPT.swift", *sorted((ROOT / "Kernel").glob("ZFS*.swift")),
                    Path(__file__).with_name("ZFSCheckpointProbe.swift"), "-o", tool], check=True)
    return tool


def inspect(tool, arch, disk):
    result = subprocess.check_output([tool, arch, disk], text=True)
    values = result.split()
    if len(values) != len(Pool._fields) or not all(value.isdecimal() for value in values):
        raise ValueError("Invalid Swift probe result")
    pool = Pool(*map(int, values))
    if (pool.start < 34 or pool.sectors < 9216 or not pool.guid or
            pool.start + pool.sectors > disk.stat().st_size // 512 - 33):
        raise ValueError("Invalid ZFS partition geometry")
    return pool


def verify_pool(old, renewed):
    if old[:5] != renewed[:5] or renewed.txg <= old.txg:
        raise RuntimeError("Expected a newer transaction group on the same boot dataset")
    if renewed.writable != 1 or not renewed.capacity or renewed.remaining != renewed.capacity:
        raise RuntimeError("FreeBSD did not leave a fresh writable SwiftBSD intent log")


def payload(path, pool):
    # Only the ZFS partition of our private copy is attached as vtbd2.
    # No executable from the target's filesystem is run by the installer.
    script = f"""set -eu
test "$(diskinfo /dev/vtbd2 | awk '{{print $3}}')" = "{pool.sectors * 512}"
kldload -n zfs
zpool import -N -R /mnt zroot
test "$(zpool get -H -o value guid zroot)" = "{pool.guid}"
test "$(zpool get -H -o value bootfs zroot)" = "zroot/ROOT/default"
zfs mount zroot/ROOT/default
test -f /mnt/boot/loader.efi
zpool scrub -w zroot
zpool status zroot > /tmp/status
cat /tmp/status
grep -q 'state: ONLINE' /tmp/status
grep -q 'scan: scrub repaired 0B .* with 0 errors' /tmp/status
grep -q 'errors: No known data errors' /tmp/status
tmp="$(mktemp /mnt/.swiftbsd-log.XXXXXX)"
echo renew > "$tmp"
fsync "$tmp"
rm "$tmp"
zpool export zroot
zdb -e -bc zroot
echo SWIFTBSD-CHECKPOINT-OK
echo REFERENCE-DONE
"""
    with tarfile.open(path, "x") as archive:
        installer.add(archive, "run.sh", script.encode("ascii"))


def replay(args, disk, work, pool):
    qemu, firmware, accel = runtime(args.arch, firmware=os.getenv("QEMU_FIRMWARE"), accel=args.accel)
    REFERENCE.CACHE.mkdir(parents=True, exist_ok=True)
    media_name = REFERENCE.RELEASE[args.arch][1]
    for suffix in (".img", ".img.xz"):
        cached = REFERENCE.CACHE / f"FreeBSD-15.2-RELEASE-{media_name}-mini-memstick{suffix}"
        if os.path.lexists(cached) and not stat.S_ISREG(cached.lstat().st_mode):
            raise ValueError(f"Expected regular FreeBSD media: {cached}")
    with tempfile.TemporaryDirectory(dir=REFERENCE.CACHE) as temp:
        media = REFERENCE.media(args.arch, args.fetch, Path(temp))
    if not media.is_file():
        raise ValueError("Missing regular FreeBSD media file")
    bundle, log = work / "payload.tar", work / "replay.log"
    payload(bundle, pool)
    cmd = REFERENCE.command(args.arch, qemu, firmware, media, bundle, accel, memory_mib=3072)
    cmd += ["-drive", f"file={disk},format=raw,if=virtio,offset={pool.start * 512},size={pool.sectors * 512}"]
    try:
        result = REFERENCE.run(args.arch, cmd, log, volume_mib=128, timeout=600)
        if (b"SWIFTBSD-CHECKPOINT-OK" not in result.splitlines() or
                not re.search(rb"scan: scrub repaired 0B [^\n]* with 0 errors", result) or
                b"errors: No known data errors" not in result or
                b"No leaks (block sum matches space maps exactly)" not in result):
            raise RuntimeError("FreeBSD replay, scrub or allocation verification failed")
    except RuntimeError:
        if log.is_file():
            print(log.read_bytes()[-2048:].decode("utf-8", "replace"), file=sys.stderr)
        raise


def checkpoint(args):
    image = source(args.image)
    source_format = image_format(image)
    dest = None
    if args.output is not None:
        output_format = image_format(args.output)
        dest = installer.destination(args.output)
    with tempfile.TemporaryDirectory(dir=dest.parent if dest else None, prefix=".zfs-checkpoint-") as temp:
        work = Path(temp)
        private, disk = work / "input", work / "disk.raw"
        original = stage(image, private)
        standalone(private, source_format)
        if source_format == "qcow2":
            subprocess.run(["qemu-img", "check", "-q", "-f", "qcow2", private], check=True)
        subprocess.run(["qemu-img", "convert", "-f", source_format, "-O", "raw", private, disk], check=True)
        private.unlink()
        tool = build_probe(work)
        before = inspect(tool, args.arch, disk)
        if dest is None:
            if fingerprint(image.lstat()) != original:
                raise ValueError("Source changed during inspection. Shut down the guest and retry.")
            print(f"SwiftBSD ZFS {args.arch}, txg {before.txg}")
            if before.writable:
                print(f"Writable, {before.remaining} of {before.capacity} intent log records available")
            else:
                print("Read-only, no intent log records available to SwiftBSD")
            return
        print(f"Replaying a private copy with FreeBSD 15.2 {args.arch}", flush=True)
        replay(args, disk, work, before)
        after = inspect(tool, args.arch, disk)
        verify_pool(before, after)
        ready = disk
        if output_format == "qcow2":
            ready = work / "disk.qcow2"
            subprocess.run(["qemu-img", "convert", "-f", "raw", "-O", "qcow2", disk, ready], check=True)
            standalone(ready, output_format)
            subprocess.run(["qemu-img", "check", "-q", "-f", "qcow2", ready], check=True)
            subprocess.run(["qemu-img", "compare", "-q", "-f", "raw", "-F", "qcow2", disk, ready], check=True)
        if fingerprint(image.lstat()) != original:
            raise ValueError("Source changed during replay. Shut down the guest and retry.")
        ready.chmod(0o600)
        with ready.open("rb") as file:
            os.fsync(file.fileno())
        # Hard-link publication fails atomically even if a concurrent writer
        # created a file or dangling symlink after our initial checks.
        os.link(ready, dest)
    print(f"Verified txg {before.txg} -> {after.txg}, {after.remaining} log slots available")
    print(dest)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--arch", choices=("arm64", "amd64"), required=True)
    parser.add_argument("--accel", choices=("auto", "hvf", "tcg"), default="auto")
    parser.add_argument("--fetch", action="store_true", help="download missing pinned FreeBSD media")
    parser.add_argument("image", type=Path, help="powered-off installed ZFS disk (.raw or standalone .qcow2)")
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--status", action="store_true", help="inspect available log records without starting FreeBSD")
    mode.add_argument("--output", type=Path, help="new .raw or standalone .qcow2 disk")
    checkpoint(parser.parse_args())


if __name__ == "__main__":
    try:
        main()
    except (OSError, RuntimeError, ValueError, subprocess.SubprocessError) as error:
        sys.exit(str(error))
