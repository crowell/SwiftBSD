"""Exercise mirrored GPT validation on sparse FreeBSD-style disk images."""
from pathlib import Path
from struct import pack_into
from subprocess import run
from tempfile import TemporaryDirectory
from uuid import UUID
from zlib import crc32
import sys

CAPACITY = 20 * (1 << 21) + 2048
START = 4 * (1 << 21)
ESP = UUID("c12a7328-f81f-11d2-ba4b-00a0c93ec93b")
UFS = UUID("516e7cb6-6ecf-11d6-8ff8-00022d09712b")
ZFS = UUID("516e7cba-6ecf-11d6-8ff8-00022d09712b")
DATA = UUID("3d84bc35-a87e-46c5-bacd-a0c139cdd333")


def table(kind, packages, start=START, flags=0):
    entries = bytearray(16384)
    for i, (guid, low, high, attrs) in enumerate([
        (ESP, 40, 532519, 0), (kind, 532520, START - 41, flags),
        (DATA, start, CAPACITY - 2049, 0),
    ][:3 if packages else 2]):
        pack_into("<16s16sQQQ", entries, i * 128, guid.bytes_le, UUID(int=i + 1).bytes_le,
                  low, high, attrs)
    return entries


def header(entries, backup, guid=128, first=34, last=CAPACITY - 34):
    block = bytearray(512)
    primary, secondary = 1, CAPACITY - 1
    if backup:
        primary, secondary = secondary, primary
    pack_into("<8sIIIIQQQQ16sQIII", block, 0, b"EFI PART", 65536, 92, 0, 0, primary,
              secondary, first, last, UUID(int=guid).bytes_le, CAPACITY - 33 if backup else 2,
              128, 128, crc32(entries))
    pack_into("<I", block, 16, crc32(block[:92]))
    return block


def check(path, entries, result="reject", packages=0, *, bad_crc=False, **backup):
    with path.open("wb") as f:
        f.seek(512)
        f.write(header(entries, False))
        f.write(entries)
        f.seek((CAPACITY - 33) * 512)
        f.write(entries)
        f.write(header(entries, True, **backup))
        if bad_crc:
            f.seek(1024)
            f.write(b"X")
    run([sys.argv[1], path, result, str(packages)], check=True)


with TemporaryDirectory() as work:
    disk = Path(work) / "test.raw"
    for fs, kind in (("ufs", UFS), ("zfs", ZFS)):
        check(disk, table(kind, False), fs)
        check(disk, table(kind, True), fs, CAPACITY - 2048 - START)
        check(disk, table(kind, True, start=START - 500))
        check(disk, table(kind, True, flags=1 << 60))
        check(disk, table(kind, True), bad_crc=True)
        check(disk, table(kind, True), guid=10)
        # Both partitions still fit and both CRCs validate individually.
        check(disk, table(kind, True), first=35)
        check(disk, table(kind, True), last=CAPACITY - 35)
    check(disk, table(ESP, True))
    print("Native GPT validation passed")
