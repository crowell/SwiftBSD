#!/usr/bin/env python3
"""Create, validate or expand a SwiftBSD disk without modifying existing images."""
import argparse
from contextlib import contextmanager
import fcntl
import os
import re
import stat
import struct
import sys
import tempfile
import zlib
from pathlib import Path
from typing import NamedTuple


class Format(NamedTuple):
    size: int
    slot_bytes: int
    version: bytes
    slots: int

    @property
    def desktop(self):
        return self.version in (b"3", b"7")

    @property
    def starts(self):
        return (1, self.size // 1024 + 1)

    @property
    def blocks(self):
        if self.version == b"7":
            # Sector 0 holds the identity. The second bank has one fewer
            # sector than the first, so use the smaller common capacity.
            return (self.size // 1024 - self.slots - 2) // (POOL_BLOCK // 512)
        return POOL_BLOCKS

    @property
    def identity(self):
        return b"SwiftBSD Data v" + self.version + struct.pack("<Q", self.size // 512) + bytes(488)

    @property
    def magic(self):
        return b"SBSDBNK" + self.version


DATA = Format(16 << 20, 65536, b"1", 96)
PACKAGES = Format(320 << 20, 1 << 20, b"2", 128)
DESKTOP = Format(1536 << 20, 2 << 20, b"3", 320)
POOL_BLOCK = 65536
POOL_BLOCKS = 11776
POOL_SLOTS = 8192
LARGE_SLOTS = 131040  # slots 32..131071, including directories
DIRECTORIES = (b"bin", b"lib", b"libexec", b"share", b"man", b"include", b"pkgdb", b"cache",
               b"repo", b"local", b"sbin", b"etc")


def account_mode(name):
    """Match the FreeBSD pw(8) and pwd_mkdb(8) names in DataVolume.Account."""
    if name in (b"master.passwd", b"spwd.db", b"spwd.db.tmp") or re.fullmatch(rb"pw\.[a-zA-Z0-9]{6}", name):
        return 0o600
    if name in (b"group", b"passwd", b"pwd.db", b"pwd.db.tmp") or re.fullmatch(
            rb"(group\.[a-zA-Z0-9]{6}|pw\.[a-zA-Z0-9]{6}\.orig)", name):
        return 0o644
    return None


def desktop_format(gib):
    if not 4 <= gib <= 64:
        raise SystemExit("Desktop disk size must be a whole number of GiB from 4 through 64")
    return Format(gib << 30, POOL_BLOCK, b"7", LARGE_SLOTS)


def publish(disk, start, layout, gen, directory):
    checksum = zlib.crc32(directory)
    if layout.version == b"7":
        checksum |= (len(directory) // 512) << 32
    header = struct.pack("<8sQQ", layout.magic, gen, checksum)
    disk.seek(start * 512)
    disk.write((header + struct.pack("<Q", zlib.crc32(header))).ljust(512, b"\0"))
    disk.write(directory)


def generation(disk, start, layout=DATA, *, copy_to=None):
    """Check one snapshot independently of the guest filesystem driver."""
    disk.seek(start * 512)
    header = disk.read(512)
    if len(header) != 512:
        return 0
    tag, gen, crc, check = struct.unpack_from("<8sQQQ", header)
    pooled = layout == DESKTOP and tag in (b"SBSDBNK4", b"SBSDBNK5", b"SBSDBNK6")
    if (not pooled and tag != layout.magic) or not gen or zlib.crc32(header[:24]) != check:
        return 0
    slots = count = layout.slots
    if pooled:
        slots = 2048 if tag == b"SBSDBNK4" else POOL_SLOTS
    pooled = pooled or layout.version == b"7"
    if pooled:
        count, crc = crc >> 32, crc & 0xffffffff
        if not 1 <= count <= slots:
            return 0
    directory = disk.read(count * 512)
    if len(directory) != count * 512 or zlib.crc32(directory) != crc:
        return 0
    if copy_to:
        destination, offset, target = copy_to
        directory = bytearray(directory)
    parents, dirs, names = {}, set(), set()
    # Bounded even for a full 64 GiB image. A set of Python integers
    # would use tens of MiB just to detect overlapping payloads.
    occupied = bytearray(layout.blocks if pooled else 7)
    regular, links = set(), set()
    for slot in range(count):
        record = directory[slot * 512:(slot + 1) * 512]
        length, parent, kind = record[:3]
        if not length:
            continue
        name = bytes(record[64:64 + length])
        if layout.desktop:
            parent |= record[4] << 8
            if layout.version == b"7":
                if record[5] > 1:
                    return 0
                parent |= record[5] << 16
            elif pooled and record[5]:
                return 0
        if struct.unpack_from("<H", record, 6)[0] & ~0x8a81:
            return 0  # Unknown user file flags
        mode, uid, gid, size, crc = struct.unpack_from("<5Q", record, 8)
        if layout != DATA:
            n = record[3]
            if n:
                path = bytes(record[384:384 + n])
                local = layout.desktop and (path == b"/usr/local" or path.startswith(b"/usr/local/"))
                shells = path == b"/etc" and name == b"shells" and kind == 0
                account = account_mode(name) if layout.desktop and path == b"/etc" else None
                if account is not None and (kind or uid or gid or mode & ~account):
                    return 0
                state = layout.desktop and kind == 1 and (
                    (path == b"/var" and name == b"lib") or path in (b"/var/cache", b"/var/db", b"/var/spool"))
                if (parent or n > 128 or not (local or state or shells or account is not None)
                        or b"\0" in path or any(c in (b"", b".", b"..") for c in path[1:].split(b"/"))):
                    return 0
                parent = path
        capacity = layout.slot_bytes
        payload = slot * capacity
        if pooled:
            first, = struct.unpack_from("<Q", record, 48)
            end = first + (size + POOL_BLOCK - 1) // POOL_BLOCK
            if first >= layout.blocks or end > layout.blocks or (size == 0 and first):
                return 0
            if occupied.find(b"\x01", first, end) != -1:
                return 0
            occupied[first:end] = b"\x01" * (end - first)
            payload = first * POOL_BLOCK
            capacity = (layout.blocks - first) * POOL_BLOCK
        elif layout == DESKTOP and record[5]:
            extent = record[5]
            if extent > 6 or occupied[extent] or kind != 0 or size <= layout.slot_bytes:
                return 0
            occupied[extent] = 1
            capacity = 16 << 20
            payload = layout.slots * layout.slot_bytes + (extent - 1) * capacity
        if kind == 3:
            if tag not in (b"SBSDBNK6", b"SBSDBNK7") or mode or size:
                return 0
            links.add(struct.unpack_from("<Q", record, 56)[0])
        if kind == 0 and parent != b"/etc":
            regular.add(32 + slot)
        if (kind > 3 or mode > (0o1777 if kind == 1 else 0o777)
                or max(uid, gid) >= 0xffffffff or size > capacity or (kind == 1 and size)
                or (kind == 2 and (layout == DATA or not 1 <= size <= 1023))
                or name in (b".", b"..") or b"/" in name or b"\0" in name
                or (parent, name) in names):
            return 0
        if layout != DATA and any(struct.unpack_from("<Q", record, n)[0] >= 10**9
                                      for n in (328, 344, 360, 376)):
            return 0
        names.add((parent, name))
        parents[32 + slot] = parent
        if kind == 1:
            dirs.add(32 + slot)
        if copy_to:
            # All legacy source offsets, even v3's six large extents,
            # are multiples of 64 KiB. Keep their relative placement.
            if layout.version != b"7":
                directory[slot * 512 + 5] = 0
            struct.pack_into("<Q", directory, slot * 512 + 48, payload // POOL_BLOCK if size else 0)
            destination.seek((offset + 1 + target.slots) * 512 + payload)
        if size:
            disk.seek((start + 1 + slots) * 512 + payload)
            digest = chain = 0
            while size:
                n = min(size, POOL_BLOCK)
                data = disk.read(n)
                if len(data) != n or (kind == 2 and b"\0" in data):
                    return 0
                if copy_to:
                    if data.count(0) == len(data):
                        destination.seek(n, os.SEEK_CUR)
                    else:
                        destination.write(data)
                if pooled or copy_to:
                    chain = zlib.crc32(struct.pack("<I", zlib.crc32(data)), chain)
                if not pooled:
                    digest = zlib.crc32(data, digest)
                size -= n
            if (chain if pooled else digest) != crc:
                return 0
            if copy_to and not pooled:
                struct.pack_into("<Q", directory, slot * 512 + 40, chain)
    if not links.issubset(regular):
        return 0
    # Visit each parent once even when a long chain has many children.
    rooted = set()
    for parent in parents.values():
        path = set()
        while parent and isinstance(parent, int) and parent not in rooted:
            if parent not in dirs or parent in path:
                return 0
            path.add(parent)
            parent = parents[parent]
        rooted.update(path)
    if copy_to:
        publish(destination, offset, target, gen, directory)
    return gen


def boot_generation(disk, layout):
    """Validate the newest usable bank, falling back exactly as mount does."""
    def hint(start):
        # The generation field controls read order only. generation()
        # rechecks the entire header, directory and payload before use.
        disk.seek(start * 512 + 8)
        return int.from_bytes(disk.read(8), "little")

    for start in sorted(layout.starts, key=hint, reverse=True):
        valid = generation(disk, start, layout)
        if valid:
            return valid
    return 0


@contextmanager
def checked(path, layout, *, migrating=False, boot=False):
    info = path.lstat()
    if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1:
        raise SystemExit(f"Refusing non-disk path {path}")
    if layout.desktop and info.st_size != DESKTOP.size:
        if info.st_size % (1 << 30):
            raise SystemExit(f"Unexpected desktop disk size at {path}")
        layout = desktop_format(info.st_size >> 30)
    elif layout.desktop:
        layout = DESKTOP
    if info.st_size != layout.size:
        raise SystemExit(f"Unexpected disk size at {path}")
    with os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), "rb") as disk:
        if migrating:
            # Detect conflicting POSIX locks where supported. Also check
            # file identity and timestamps again before publishing the copy.
            fcntl.lockf(disk, fcntl.LOCK_SH | fcntl.LOCK_NB)
        if not os.path.samestat(info, os.fstat(disk.fileno())) or disk.read(512) != layout.identity:
            raise SystemExit(f"Unrecognized SwiftBSD data disk {path}")
        # Explicit --check and migration always inspect both snapshots.
        if boot and not migrating:
            banks = [boot_generation(disk, layout)]
        else:
            banks = [generation(disk, sector, layout) for sector in layout.starts]
        if not any(banks):
            raise SystemExit(f"No intact SwiftBSD snapshots on {path}. Original disk left unchanged.")
        yield disk, layout, banks, info


def verify(path, layout=DATA, *, boot=False):
    with checked(path, layout, boot=boot) as (_, actual, banks, _):
        print(f"{path} verified, newest usable generation {max(banks)} ({actual.size >> 20} MiB)")


def snapshot_headers(disk, layout):
    # Retain the identity and both headers, including their directory CRCs.
    result = []
    for sector in (0, *layout.starts):
        disk.seek(sector * 512)
        result.append(disk.read(512))
    return result


def same_source(before, after):
    return os.path.samestat(before, after) and all(
        getattr(before, field, None) == getattr(after, field, None)
        for field in ("st_size", "st_mtime_ns", "st_nlink", "st_mode", "st_uid", "st_gid",
                      "st_flags", "st_gen", "st_blocks", "st_birthtime"))


def expand(path, target, layout):
    """Copy every intact snapshot to a new sparse v7 image. Stop QEMU first."""
    if os.path.lexists(target):
        raise SystemExit(f"Refusing to replace existing destination {target}")
    with checked(path, DESKTOP, migrating=True) as (source, old, banks, original):
        if layout.size < old.size:
            raise SystemExit("Cannot shrink a desktop disk with --expand-to")
        target.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
        headers = snapshot_headers(source, old)
        for attempt in range(2):
            with tempfile.NamedTemporaryFile(dir=target.parent, prefix=".swiftbsd-") as disk:
                disk.truncate(layout.size)
                disk.write(layout.identity)
                for start, new, expected in zip(old.starts, layout.starts, banks):
                    if expected:
                        copied = generation(source, start, old, copy_to=(disk, new, layout))
                        if copied != expected:
                            raise SystemExit("Source changed during expansion")
                disk.flush()
                os.fsync(disk.fileno())
                if [generation(disk, sector, layout) for sector in layout.starts] != banks:
                    raise SystemExit("Expanded snapshots failed verification")
                current = snapshot_headers(source, old)
                now = path.lstat()
                if current != headers or not same_source(original, now):
                    raise SystemExit("Source changed during expansion")
                if now.st_ctime_ns == original.st_ctime_ns:
                    os.link(disk.name, target)
                    break
                # FreeBSD 15.2 UFS soft updates can advance ctime again after
                # rename/unlink (upstream bc0fb63de102). Discard this copy.
                # Retry once under the same lock, including the full CRC scan.
                if attempt or not sys.platform.startswith("freebsd"):
                    raise SystemExit("Source changed during expansion")
                original = now
                if [generation(source, start, old) for start in old.starts] != banks:
                    raise SystemExit("Source changed during expansion")
    print(f"Created {target} ({layout.size >> 30} GiB), newest usable generation {max(banks)}")


def prepare(path, layout=DATA):
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    if os.path.lexists(path):
        return verify(path, layout, boot=True)
    # Publish a complete, flushed image with an atomic no-replace link.
    # A crash before publication cannot expose a partially formatted disk.
    with tempfile.NamedTemporaryFile(dir=path.parent, prefix=".swiftbsd-") as disk:
        directory = bytearray((3 if layout.version == b"7" else layout.slots) * 512)
        if layout.desktop:
            for i, name in enumerate((b"pkgdb", b"cache", b"repo")):
                struct.pack_into("<BBB5xQ", directory, i * 512, len(name), 0, 1, 0o755)
                directory[i * 512 + 64:i * 512 + 64 + len(name)] = name
        if layout == PACKAGES:
            for i, name in enumerate(DIRECTORIES):
                # /usr/local resolves into this disk. Keep the bootstrap
                # program and initial pkg configuration on the base image.
                parent = 0 if name in (b"pkgdb", b"cache", b"repo", b"local") else 41
                struct.pack_into("<BBB5xQ", directory, i * 512, len(name), parent, 1, 0o755)
                directory[i * 512 + 64:i * 512 + 64 + len(name)] = name
            links = ((42, b"pkg", b"pkg-static"), (42, b"pkg-static", b"/packages/pkg-static"),
                     (43, b"pkg.conf", b"/packages/pkg.conf"))
            for i, (parent, name, target) in enumerate(links, start=len(DIRECTORIES)):
                struct.pack_into("<BBB5x5Q", directory, i * 512, len(name), parent, 2,
                                 0o777, 0, 0, len(target), zlib.crc32(target))
                directory[i * 512 + 64:i * 512 + 64 + len(name)] = name
                disk.seek((2 + layout.slots) * 512 + i * layout.slot_bytes)
                disk.write(target)
            disk.seek(0)
        disk.truncate(layout.size)
        disk.write(layout.identity)
        publish(disk, 1, layout, 1, directory)
        disk.flush()
        os.fsync(disk.fileno())
        os.link(disk.name, path)
    print(f"Created {path} ({layout.size >> 20} MiB)")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--check", action="store_true", help="verify snapshots without creating a file")
    formats = parser.add_mutually_exclusive_group()
    formats.add_argument("--desktop", action="store_true", help="use an Xfce package disk")
    formats.add_argument("--packages", action="store_true", help="use a dedicated 320 MiB v2 package disk")
    parser.add_argument("--size-gib", type=int, metavar="N",
                        help="new v7 desktop disk size in GiB (4-64), ignored for an existing disk")
    parser.add_argument("--expand-to", type=Path, metavar="NEWFILE",
                        help="copy a stopped desktop guest's valid snapshots to a new v7 disk (default 16 GiB)")
    parser.add_argument("path", type=Path)
    args = parser.parse_args()
    if args.expand_to and (args.check or args.packages):
        parser.error("--expand-to needs a desktop disk and cannot be combined with --check")
    if args.size_gib is not None and not (args.desktop or args.expand_to):
        parser.error("--size-gib requires --desktop or --expand-to")
    layout = DESKTOP if args.desktop else PACKAGES if args.packages else DATA
    if args.size_gib is not None:
        layout = desktop_format(args.size_gib)
    try:
        if args.expand_to:
            expand(args.path, args.expand_to, layout if args.size_gib is not None else desktop_format(16))
        else:
            (verify if args.check else prepare)(args.path, layout)
    except OSError as error:
        raise SystemExit(f"Disk operation failed: {error}") from error
