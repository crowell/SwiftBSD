"""An 80 MiB GPT disk with one FAT32 ESP and EFI/BOOT/BOOTX64.EFI.

Fixed 512-byte sectors and single-sector clusters. All three directories
fit in one cluster each, followed by one contiguous file. No device access.
"""
from pathlib import Path
from struct import pack, pack_into
from uuid import UUID, uuid5
from zlib import crc32
import os
import sys
import tempfile


def build(app):
    sectors = 80 * 2048
    start, end = 2048, sectors - 2048  # end is exclusive
    disk = bytearray(sectors * 512)
    serial = crc32(app)
    esp_type = UUID("c12a7328-f81f-11d2-ba4b-00a0c93ec93b")
    disk_id = uuid5(esp_type, f"SwiftBSD-{serial:08x}")

    # Protective MBR and two GPT headers with their own partition arrays.
    pack_into("<B3sB3sII", disk, 446, 0, b"\0\2\0", 0xee, b"\xff"*3, 1, sectors - 1)
    disk[510:512] = b"\x55\xaa"
    entries = bytearray(128 * 128)
    pack_into("<16s16sQQQ72s", entries, 0, esp_type.bytes_le, uuid5(disk_id, "ESP").bytes_le,
              start, end - 1, 0, "SwiftBSD".encode("utf-16le"))
    for current, backup, table in [(1, sectors - 1, 2), (sectors - 1, 1, sectors - 33)]:
        pos = 512 * current
        disk[512 * table:512 * table + len(entries)] = entries
        pack_into("<8sIIIIQQQQ16sQIII", disk, pos, b"EFI PART", 0x10000, 92, 0, 0,
                  current, backup, 34, sectors - 34, disk_id.bytes_le,
                  table, 128, 128, crc32(entries))
        pack_into("<I", disk, pos + 16, crc32(disk[pos:pos + 92]))

    # Two FATs, each containing 128 entries per sector. Entry 2 is the root.
    reserved = 32
    fat_sectors = (end - start - reserved + 2 + 129) // 130
    data = start + reserved + 2 * fat_sectors
    count = (len(app) + 511) // 512
    if not count or count + 3 >= end - data:
        raise ValueError("EFI application does not fit")
    label = b"SWIFTBSD   "
    for sector in (start, start + 6):
        pos = sector * 512
        pack_into("<3s8sHBHBHHBHHHII", disk, pos, b"\xeb\x58\x90", b"SWIFTBSD",
                  512, 1, reserved, 2, 0, 0, 0xf8, 0, 63, 255, start, end - start)
        pack_into("<IHHIHH", disk, pos + 36, fat_sectors, 0, 0, 2, 1, 6)
        pack_into("<BBBI11s8s", disk, pos + 64, 0x80, 0, 0x29, serial, label, b"FAT32   ")
        disk[pos + 90:pos + 94] = b"\xfa\xf4\xeb\xfd"
        disk[pos + 510:pos + 512] = b"\x55\xaa"
        pack_into("<I", disk, pos + 512, 0x41615252)
        pack_into("<III12xI", disk, pos + 512 + 484, 0x61417272,
                  end - data - count - 3, count + 5, 0xaa550000)

    fat = bytearray(fat_sectors * 512)
    eof = 0x0fffffff
    pack_into("<5I", fat, 0, 0x0ffffff8, eof, eof, eof, eof)
    for cluster in range(5, count + 5):
        pack_into("<I", fat, cluster * 4, cluster + 1 if cluster < count + 4 else eof)
    for sector in (start + reserved, start + reserved + fat_sectors):
        disk[sector * 512:sector * 512 + len(fat)] = fat

    def entry(directory, index, name, first, attr=0x10, length=0):
        offset = (data + directory - 2) * 512 + index * 32
        pack_into("<11sB4xHH4xHHI", disk, offset, name.ljust(11), attr,
                  0x21, 0x21, 0x21, first, length)  # 1980-01-01

    entry(2, 0, label, 0, 0x08)
    entry(2, 1, b"EFI", 3)
    for directory, parent in [(3, 0), (4, 3)]:
        entry(directory, 0, b".", directory)
        entry(directory, 1, b"..", parent)
    entry(3, 2, b"BOOT", 4)
    entry(4, 2, b"BOOTX64 EFI", 5, 0x20, len(app))
    pos = (data + 3) * 512
    disk[pos:pos + len(app)] = app
    return disk


if __name__ == "__main__":
    source, output = map(Path, sys.argv[1:])
    payload = build(source.read_bytes())
    with tempfile.NamedTemporaryFile(dir=output.parent, delete=False) as temp:
        temp.write(payload)
    os.replace(temp.name, output)
