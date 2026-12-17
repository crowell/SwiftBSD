#!/usr/bin/env python3
"""Initialize a new SwiftBSD data disk or validate an existing disk without writing to it."""
import argparse
import os
import stat
import struct
import tempfile
import zlib
from pathlib import Path

SIZE = 16 << 20
IDENTITY = b"SwiftBSD Data v1" + struct.pack("<Q", SIZE // 512) + bytes(488)


def generation(disk, start):
    """Check one snapshot independently of the guest filesystem driver."""
    disk.seek(start * 512)
    header = disk.read(512)
    tag, gen, crc, check = struct.unpack_from("<8sQQQ", header)
    if tag != b"SBSDBNK1" or not gen or zlib.crc32(header[:24]) != check:
        return 0
    directory = disk.read(96 * 512)
    if len(directory) != 96 * 512 or zlib.crc32(directory) != crc:
        return 0
    parents, dirs, names = {}, set(), set()
    for slot in range(96):
        record = directory[slot * 512:(slot + 1) * 512]
        length, parent, kind = record[:3]
        if not length:
            continue
        mode, uid, gid, size, crc = struct.unpack_from("<5Q", record, 8)
        name = record[64:64 + length]
        if (kind > 1 or mode > (0o1777 if kind else 0o777)
                or max(uid, gid) >= 0xffffffff or size > 65536 or (kind and size)
                or name in (b".", b"..") or b"/" in name or b"\0" in name
                or (parent, name) in names):
            return 0
        names.add((parent, name))
        parents[32 + slot] = parent
        if kind:
            dirs.add(32 + slot)
        if size:
            disk.seek((start + 97 + slot * 128) * 512)
            data = disk.read(size)
            if len(data) != size or zlib.crc32(data) != crc:
                return 0
    for parent in parents.values():
        path = set()
        while parent:
            if parent not in dirs or parent in path:
                return 0
            path.add(parent)
            parent = parents[parent]
    return gen


def verify(path):
    info = path.lstat()
    if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1 or info.st_size != SIZE:
        raise SystemExit(f"Refusing non-disk path {path}")
    with os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), "rb") as disk:
        if not os.path.samestat(info, os.fstat(disk.fileno())) or disk.read(512) != IDENTITY:
            raise SystemExit(f"Unrecognized SwiftBSD data disk {path}")
        banks = [generation(disk, sector) for sector in (1, 16385)]
    if not any(banks):
        raise SystemExit(f"No intact SwiftBSD snapshots on {path}. Original disk left unchanged.")
    print(f"{path} verified, newest usable generation {max(banks)}")


def prepare(path):
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    if os.path.lexists(path):
        return verify(path)
    # Publish a complete, flushed image with an atomic no-replace link.
    # A crash before publication cannot expose a partially formatted disk.
    with tempfile.NamedTemporaryFile(dir=path.parent, prefix=".swiftbsd-") as disk:
        disk.truncate(SIZE)
        disk.write(IDENTITY)
        header = b"SBSDBNK1" + struct.pack("<QQ", 1, zlib.crc32(bytes(96 * 512)))
        disk.write(header + struct.pack("<Q", zlib.crc32(header)))
        disk.flush()
        os.fsync(disk.fileno())
        os.link(disk.name, path)
    print(f"Created {path} (16 MiB)")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--check", action="store_true", help="verify snapshots without creating a file")
    parser.add_argument("path", type=Path)
    args = parser.parse_args()
    (verify if args.check else prepare)(args.path)
