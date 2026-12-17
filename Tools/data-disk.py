#!/usr/bin/env python3
"""Initialize a new SwiftBSD data disk, or verify the identity of an existing one."""
import argparse
import os
import stat
import struct
import zlib
from pathlib import Path

SIZE = 16 << 20
IDENTITY = b"SwiftBSD Data v1" + struct.pack("<Q", SIZE // 512) + bytes(488)


def prepare(path):
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    try:
        fd = os.open(path, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
    except FileExistsError:
        info = path.lstat()
        if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1 or info.st_size != SIZE:
            raise SystemExit(f"Refusing non-disk path {path}")
        with os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW), "rb") as disk:
            if disk.read(512) != IDENTITY:
                raise SystemExit(f"Unrecognized SwiftBSD data disk {path}")
        return
    with os.fdopen(fd, "wb") as disk:
        disk.truncate(SIZE)
        disk.write(IDENTITY)
        # Bank 0, generation one, all 96 records unallocated.
        header = b"SBSDBNK1" + struct.pack("<QQ", 1, zlib.crc32(bytes(96 * 512)))
        disk.write(header + struct.pack("<Q", zlib.crc32(header)))
        disk.flush()
        os.fsync(disk.fileno())
    print(f"Created {path} (16 MiB)")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("path", type=Path)
    prepare(parser.parse_args().path)
