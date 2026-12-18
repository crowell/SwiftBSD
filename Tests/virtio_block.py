"""Construct only the first 34 sectors and the SwiftBSD volume identity."""
from pathlib import Path
from struct import pack, pack_into
from subprocess import run
from tempfile import TemporaryDirectory
from zlib import crc32
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Arch/uefi"))
import manifest
from pack import partition_tables

GIB = 1 << 21
FIRST = 1023 * 2048
SERIAL = "SwiftBSD-pkg3"
TABLE = 1024
DATA = TABLE + 128


def identity(sectors):
    tag = b"SwiftBSD Data v7" if sectors >= 4 * GIB else b"SwiftBSD Data v3"
    return pack("<16sQ488x", tag, sectors)


def checksum(prefix):
    pack_into("<I", prefix, 512 + 88, crc32(prefix[TABLE:34 * 512]))
    pack_into("<I", prefix, 512 + 16, 0)
    pack_into("<I", prefix, 512 + 16, crc32(prefix[512:512 + 92]))


def installed(size, esp_end=511 * 2048):
    prefix, _ = partition_tables(size, 2048, esp_end, 123, (FIRST, size - GIB))
    return prefix + identity(size - GIB)


def check(path, prefix, size, accepted, first=FIRST, serial=""):
    path.write_bytes(prefix)
    length = size - (GIB if first else 0) if accepted else 0
    run([sys.argv[1], path, str(size), serial, str(first), str(length)], check=True)


def tests(path):
    for gib in range(5, 66):
        prefix, _ = manifest.geometry(992 << 20, 123, gib)
        volume = manifest.DATA["desktop_format"](gib - 1)
        check(path, prefix + volume.identity, gib * GIB, True)
    for size in (5 * GIB, 65 * GIB):
        check(path, installed(size, 79 * 2048), size, True)
        check(path, installed(size, FIRST), size, True)
    for size in (4 * GIB, 5 * GIB + 1, 66 * GIB):
        check(path, installed(size), size, False, serial=SERIAL)

    size = 6 * GIB
    prefix = installed(size)
    # Stale checksums, invalid identity tag, size or reserved data.
    for pos in (512 + 56, DATA + 16, -512, -496, -1):
        changed = prefix.copy()
        changed[pos] ^= 1
        check(path, changed, size, False, serial=SERIAL)

    # Check layout independently of the CRCs. Include hybrid MBR,
    # extra/overlapping partitions, duplicate GUID and bad name padding.
    for pos in (450, 466, 510, 512, 512 + 12, 512 + 20, 512 + 24, 512 + 32,
                512 + 40, 512 + 48, 512 + 72, 512 + 80, 512 + 84,
                TABLE, TABLE + 32, TABLE + 40, TABLE + 56,
                DATA, DATA + 32, DATA + 40, DATA + 48, DATA + 57, DATA + 127,
                DATA + 128, 34 * 512 - 1):
        changed = prefix.copy()
        changed[pos] ^= 1
        checksum(changed)
        check(path, changed, size, False, serial=SERIAL)
    for pos, replacement in (
        (TABLE + 40, pack("<Q", FIRST + 16 * 2048 - 1)),
        (DATA + 40, b"\xff" * 8),
        (DATA + 16, prefix[TABLE + 16:TABLE + 32]),
    ):
        changed = prefix.copy()
        changed[pos:pos + len(replacement)] = replacement
        checksum(changed)
        check(path, changed, size, False)

    for size in (3 * GIB // 2, 4 * GIB, 5 * GIB, 64 * GIB, 65 * GIB):
        raw = identity(size) + bytes(33 * 512)
        check(path, raw, size, size <= 64 * GIB, first=0, serial=SERIAL)
        check(path, raw, size, False, first=0)
        check(path, raw, size, False, first=0, serial=SERIAL + "x")


if __name__ == "__main__":
    with TemporaryDirectory() as folder:
        tests(Path(folder) / "disk")
    print("Virtio raw serial, GPT layout, volume identity and paired partition I/O passed")
