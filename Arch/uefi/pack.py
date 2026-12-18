"""Build a GPT disk with a FAT32 ESP, an EFI boot application and optional BASE.IMG.

All three directories fit in one cluster each, followed by contiguous
files. Stream the large immutable volume separately. No device access.
"""
from mmap import mmap
from pathlib import Path
from struct import pack_into, unpack
from uuid import UUID, uuid5
from zlib import crc32
import argparse
import tempfile


MACHINES = {"x86_64": (b"BOOTX64 EFI", 62), "arm64": (b"BOOTAA64EFI", 183)}


DATA_TYPE = UUID("3d84bc35-a87e-46c5-bacd-a0c139cdd333")


def partition_tables(sectors, start, end, serial, data=None):
    esp_type = UUID("c12a7328-f81f-11d2-ba4b-00a0c93ec93b")
    disk_id = uuid5(esp_type, f"SwiftBSD-{serial:08x}")

    # Protective MBR and two GPT headers with their own partition arrays.
    mbr = bytearray(512)
    pack_into("<B3sB3sII", mbr, 446, 0, b"\0\2\0", 0xee, b"\xff"*3, 1, sectors - 1)
    mbr[510:512] = b"\x55\xaa"
    entries = bytearray(128 * 128)
    pack_into("<16s16sQQQ72s", entries, 0, esp_type.bytes_le, uuid5(disk_id, "ESP").bytes_le,
              start, end - 1, 0, "SwiftBSD".encode("utf-16le"))
    if data:
        first, count = data
        if first < end or first + count > sectors - 33:
            raise ValueError("data partition overlaps EFI or backup GPT")
        pack_into("<16s16sQQQ72s", entries, 128, DATA_TYPE.bytes_le, uuid5(disk_id, "data").bytes_le,
                  first, first + count - 1, 0, "SwiftBSD Data".encode("utf-16le"))
    headers = []
    for current, backup, table in [(1, sectors - 1, 2), (sectors - 1, 1, sectors - 33)]:
        header = bytearray(512)
        pack_into("<8sIIIIQQQQ16sQIII", header, 0, b"EFI PART", 0x10000, 92, 0, 0,
                  current, backup, 34, sectors - 34, disk_id.bytes_le,
                  table, 128, 128, crc32(entries))
        pack_into("<I", header, 16, crc32(header[:92]))
        headers.append(header)
    return mbr + headers[0] + entries, entries + headers[1]


def build(disk, app, base_size, arch="x86_64"):
    sectors = len(disk) // 512
    cluster = 8 if sectors >= 320 * 2048 else 1
    cluster_bytes = cluster * 512
    start, end = 2048, sectors - 2048  # end is exclusive
    serial = crc32(app)
    primary, backup = partition_tables(sectors, start, end, serial)
    disk[:len(primary)] = primary
    disk[-len(backup):] = backup

    # Two FATs, each containing 128 entries per sector. Entry 2 is the root.
    reserved = 32
    capacity = 128 * cluster + 2
    fat_sectors = (end - start - reserved + 2 * cluster + capacity - 1) // capacity
    data = start + reserved + 2 * fat_sectors
    available = (end - data) // cluster
    app_count = (len(app) + cluster_bytes - 1) // cluster_bytes
    base_count = (base_size + cluster_bytes - 1) // cluster_bytes
    count = app_count + base_count
    if not app_count or count + 3 >= available or available < 65525:
        raise ValueError("files do not fit in FAT32 volume")
    label = b"SWIFTBSD   "
    for sector in (start, start + 6):
        pos = sector * 512
        pack_into("<3s8sHBHBHHBHHHII", disk, pos, b"\xeb\x58\x90", b"SWIFTBSD",
                  512, cluster, reserved, 2, 0, 0, 0xf8, 0, 63, 255, start, end - start)
        pack_into("<IHHIHH", disk, pos + 36, fat_sectors, 0, 0, 2, 1, 6)
        pack_into("<BBBI11s8s", disk, pos + 64, 0x80, 0, 0x29, serial, label, b"FAT32   ")
        disk[pos + 90:pos + 94] = b"\xfa\xf4\xeb\xfd"
        disk[pos + 510:pos + 512] = b"\x55\xaa"
        pack_into("<I", disk, pos + 512, 0x41615252)
        pack_into("<III12xI", disk, pos + 512 + 484, 0x61417272,
                  available - count - 3, count + 5, 0xaa550000)

    fat = bytearray(fat_sectors * 512)
    eof = 0x0fffffff
    pack_into("<5I", fat, 0, 0x0ffffff8, eof, eof, eof, eof)
    for number in range(5, count + 5):
        last = number == app_count + 4 or number == count + 4
        pack_into("<I", fat, number * 4, eof if last else number + 1)
    for sector in (start + reserved, start + reserved + fat_sectors):
        disk[sector * 512:sector * 512 + len(fat)] = fat

    def entry(directory, index, name, first, attr=0x10, length=0):
        offset = data * 512 + (directory - 2) * cluster_bytes + index * 32
        pack_into("<11sB4xHHH2xHHI", disk, offset, name.ljust(11), attr,
                  0x21, 0x21, first >> 16, 0x21, first & 0xffff, length)  # 1980-01-01

    entry(2, 0, label, 0, 0x08)
    entry(2, 1, b"EFI", 3)
    if base_size:
        entry(2, 2, b"BASE    IMG", 5 + app_count, 0x20, base_size)
    for directory, parent in [(3, 0), (4, 3)]:
        entry(directory, 0, b".", directory)
        entry(directory, 1, b"..", parent)
    entry(3, 2, b"BOOT", 4)
    entry(4, 2, MACHINES[arch][0], 5, 0x20, len(app))
    pos = data * 512 + 3 * cluster_bytes
    disk[pos:pos + len(app)] = app
    return pos + app_count * cluster_bytes


def write_image(source, output, base, arch="x86_64"):
    if output.resolve() == source.resolve() or (base and output.resolve() == base.resolve()):
        raise ValueError("output must differ from input files")
    app = source.read_bytes()
    size = base.stat().st_size if base else 0
    if base and not 24 <= size < 1 << 30:
        raise ValueError("invalid BASE.IMG size")
    # Round the extra space up to 16 MiB. Leave unused sectors sparse.
    unit = 16 << 20
    length = (80 << 20) + (size + unit - 1) // unit * unit
    with tempfile.NamedTemporaryFile(dir=output.parent, delete=False) as temp:
        path = Path(temp.name)
        try:
            temp.truncate(length)
            with mmap(temp.fileno(), length) as disk:
                offset = build(disk, app, size, arch)
            if base:
                temp.seek(offset)
                with base.open("rb") as data:
                    for pos in range(0, size, 1 << 20):
                        n = min(size - pos, 1 << 20)
                        block = data.read(n)
                        if len(block) != n:
                            raise ValueError("truncated BASE.IMG")
                        if not pos and unpack("<4sII", block[:12]) != (b"SBF1", MACHINES[arch][1], size):
                            raise ValueError(f"expected {arch} SBF1 image of matching size")
                        temp.write(block)
                    if data.read(1):
                        raise ValueError("BASE.IMG grew while packing")
            temp.flush()
            path.replace(output)
        finally:
            path.unlink(missing_ok=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("base", type=Path, nargs="?")
    parser.add_argument("--arch", choices=MACHINES, default="x86_64")
    args = parser.parse_args()
    write_image(args.source, args.output, args.base, args.arch)
