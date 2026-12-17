#!/usr/bin/env python3
"""Initialize a new SwiftBSD data disk or validate an existing disk without writing to it."""
import argparse
import os
import stat
import struct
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
DIRECTORIES = (b"bin", b"lib", b"libexec", b"share", b"man", b"include", b"pkgdb", b"cache",
               b"repo", b"local", b"sbin", b"etc")


def generation(disk, start, layout=DATA):
    """Check one snapshot independently of the guest filesystem driver."""
    disk.seek(start * 512)
    header = disk.read(512)
    tag, gen, crc, check = struct.unpack_from("<8sQQQ", header)
    pooled = layout == DESKTOP and tag in (b"SBSDBNK4", b"SBSDBNK5", b"SBSDBNK6")
    if (not pooled and tag != layout.magic) or not gen or zlib.crc32(header[:24]) != check:
        return 0
    slots = count = layout.slots
    if pooled:
        slots = 2048 if tag == b"SBSDBNK4" else POOL_SLOTS
        count, crc = crc >> 32, crc & 0xffffffff
        if not 1 <= count <= slots:
            return 0
    directory = disk.read(count * 512)
    if len(directory) != count * 512 or zlib.crc32(directory) != crc:
        return 0
    parents, dirs, names, extents = {}, set(), set(), set()
    regular, links = set(), set()
    for slot in range(count):
        record = directory[slot * 512:(slot + 1) * 512]
        length, parent, kind = record[:3]
        if not length:
            continue
        name = record[64:64 + length]
        if layout == DESKTOP:
            parent |= record[4] << 8
        if layout != DATA:
            n = record[3]
            if n:
                path = record[384:384 + n]
                local = layout == DESKTOP and (path == b"/usr/local" or path.startswith(b"/usr/local/"))
                shells = path == b"/etc" and name == b"shells" and kind == 0
                if (parent or n > 128 or not (local or shells)
                        or b"\0" in path or any(c in (b"", b".", b"..") for c in path[1:].split(b"/"))):
                    return 0
                parent = path
        mode, uid, gid, size, crc = struct.unpack_from("<5Q", record, 8)
        capacity = layout.slot_bytes
        payload = slot * capacity
        if pooled:
            first, = struct.unpack_from("<Q", record, 48)
            end = first + (size + POOL_BLOCK - 1) // POOL_BLOCK
            if record[5] or first >= POOL_BLOCKS or end > POOL_BLOCKS or (size == 0 and first):
                return 0
            if not extents.isdisjoint(range(first, end)):
                return 0
            extents.update(range(first, end))
            payload = first * POOL_BLOCK
            capacity = (POOL_BLOCKS - first) * POOL_BLOCK
        elif layout == DESKTOP and record[5]:
            extent = record[5]
            if extent > 6 or extent in extents or kind != 0 or size <= layout.slot_bytes:
                return 0
            extents.add(extent)
            capacity = 16 << 20
            payload = layout.slots * layout.slot_bytes + (extent - 1) * capacity
        if kind == 3:
            if tag != b"SBSDBNK6" or mode or size:
                return 0
            links.add(struct.unpack_from("<Q", record, 56)[0])
        if kind == 0:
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
        if size:
            disk.seek((start + 1 + slots) * 512 + payload)
            digest = 0
            while size:
                n = min(size, POOL_BLOCK)
                data = disk.read(n)
                if len(data) != n or (kind == 2 and b"\0" in data):
                    return 0
                if pooled:
                    data = struct.pack("<I", zlib.crc32(data))
                digest = zlib.crc32(data, digest)
                size -= n
            if digest != crc:
                return 0
    if not links.issubset(regular):
        return 0
    for parent in parents.values():
        path = set()
        while parent and isinstance(parent, int):
            if parent not in dirs or parent in path:
                return 0
            path.add(parent)
            parent = parents[parent]
    return gen


def verify(path, layout=DATA):
    info = path.lstat()
    if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1 or info.st_size != layout.size:
        raise SystemExit(f"Refusing non-disk path {path}")
    with os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), "rb") as disk:
        if not os.path.samestat(info, os.fstat(disk.fileno())) or disk.read(512) != layout.identity:
            raise SystemExit(f"Unrecognized SwiftBSD data disk {path}")
        banks = [generation(disk, sector, layout) for sector in (1, layout.size // 1024 + 1)]
    if not any(banks):
        raise SystemExit(f"No intact SwiftBSD snapshots on {path}. Original disk left unchanged.")
    print(f"{path} verified, newest usable generation {max(banks)}")


def prepare(path, layout=DATA):
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    if os.path.lexists(path):
        return verify(path, layout)
    # Publish a complete, flushed image with an atomic no-replace link.
    # A crash before publication cannot expose a partially formatted disk.
    with tempfile.NamedTemporaryFile(dir=path.parent, prefix=".swiftbsd-") as disk:
        directory = bytearray(layout.slots * 512)
        if layout == DESKTOP:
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
        header = layout.magic + struct.pack("<QQ", 1, zlib.crc32(directory))
        disk.write((header + struct.pack("<Q", zlib.crc32(header))).ljust(512, b"\0"))
        disk.write(directory)
        disk.flush()
        os.fsync(disk.fileno())
        os.link(disk.name, path)
    print(f"Created {path} ({layout.size >> 20} MiB)")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--check", action="store_true", help="verify snapshots without creating a file")
    formats = parser.add_mutually_exclusive_group()
    formats.add_argument("--desktop", action="store_true", help="use a dedicated v3 Xfce package disk")
    formats.add_argument("--packages", action="store_true", help="use a dedicated 320 MiB v2 package disk")
    parser.add_argument("path", type=Path)
    args = parser.parse_args()
    (verify if args.check else prepare)(args.path, DESKTOP if args.desktop else PACKAGES if args.packages else DATA)
