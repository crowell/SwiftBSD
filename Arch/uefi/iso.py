"""Build an ISO 9660 installer with an El Torito EFI boot image and a GPT disk."""
import argparse
from pathlib import Path
from struct import pack, pack_into, unpack_from
import tempfile
from zlib import crc32

from pack import MACHINES


BLOCK = 2048
CATALOG, LITTLE_PATH, BIG_PATH, ROOT = 19, 20, 21, 22
ESP = 512  # ISO block at 1 MiB
ESP_SIZE = 12 << 20
PAYLOAD_OFFSET = 16 << 20  # Installer reads the disk directly from the CD.
LABEL = b"SWIFTBSD"


def fat_header(app, arch):
    """FAT16 with a fixed root, one cluster each for EFI and BOOT, then the app."""
    sectors = ESP_SIZE // 512
    # One sector per cluster and 256 FAT16 entries per sector.
    fat_sectors = sectors // 256
    root = (1 + 2 * fat_sectors) * 512
    data = root + 512 * 32  # 512 root directory entries
    header = bytearray(data + 2 * 512)
    if not app or len(header) + len(app) > ESP_SIZE:
        raise ValueError("invalid EFI installer size")

    pack_into("<3s8sHBHBHHBHHHII", header, 0, b"\xeb\x3c\x90", LABEL,
              512, 1, 1, 2, 512, sectors, 0xf8, fat_sectors, 63, 255, 0, 0)
    pack_into("<BBBI11s8s", header, 36, 0x80, 0, 0x29, crc32(app), LABEL.ljust(11), b"FAT16   ")
    header[62:66] = b"\xfa\xf4\xeb\xfd"
    header[510:512] = b"\x55\xaa"

    fat = bytearray(fat_sectors * 512)
    pack_into("<4H", fat, 0, 0xfff8, 0xffff, 0xffff, 0xffff)
    last = 3 + (len(app) + 511) // 512
    for cluster in range(4, last + 1):
        pack_into("<H", fat, 2 * cluster, 0xffff if cluster == last else cluster + 1)
    header[512:root] = fat * 2

    def entry(directory, index, name, cluster, attr=0x10, length=0):
        pack_into("<11sB4xHH4xHHI", header, directory + index * 32, name.ljust(11),
                  attr, 0x21, 0x21, 0x21, cluster, length)  # 1980-01-01

    entry(root, 0, LABEL, 0, 0x08)
    entry(root, 1, b"EFI", 2)
    for directory, cluster, parent in [(data, 2, 0), (data + 512, 3, 2)]:
        entry(directory, 0, b".", cluster)
        entry(directory, 1, b"..", parent)
    entry(data, 2, b"BOOT", 3)
    entry(data + 512, 2, MACHINES[arch][0], 4, 0x20, len(app))
    return header


def both(value, width):
    """ISO 9660 stores most numbers in both byte orders."""
    return value.to_bytes(width, "little") + value.to_bytes(width, "big")


def record(name, block, size, flags=0):
    length = (33 + len(name) + 1) & ~1
    date = bytes((80, 1, 1, 0, 0, 0, 0))
    return (bytes((length, 0)) + both(block, 4) + both(size, 4) + date +
            bytes((flags, 0, 0)) + both(1, 2) + bytes((len(name),)) + name).ljust(length, b"\0")


def write_directory(out, size):
    dot = record(b"\0", ROOT, BLOCK, 2)
    directory = (dot + record(b"\1", ROOT, BLOCK, 2) +
                 record(b"BOOT.CAT;1", CATALOG, BLOCK) +
                 record(b"EFI.IMG;1", ESP, ESP_SIZE) +
                 record(b"SWIFTBSD.IMG;1", PAYLOAD_OFFSET // BLOCK, size))

    primary = bytearray(BLOCK)
    primary[:7] = b"\1CD001\1"
    primary[8:72] = LABEL.ljust(32) * 2
    primary[80:88] = both((PAYLOAD_OFFSET + size) // BLOCK, 4)
    primary[120:140] = both(1, 2) * 2 + both(BLOCK, 2) + both(10, 4)
    pack_into("<I", primary, 140, LITTLE_PATH)
    pack_into(">I", primary, 148, BIG_PATH)
    primary[156:190] = dot
    primary[190:813] = b" " * 623
    primary[574:582] = LABEL
    primary[813:881] = b"1980010100000000\0" * 2 + b"0000000000000000\0" * 2
    primary[881] = 1
    out.seek(16 * BLOCK)
    out.write(primary)
    out.write(pack("<7s32s32xI", b"\0CD001\1", b"EL TORITO SPECIFICATION", CATALOG))
    out.seek(18 * BLOCK)
    out.write(b"\xffCD001\1")

    # EFI validation entry, then one bootable no-emulation image. El Torito
    # counts 512-byte sectors for the image size but uses CD blocks for LBAs.
    catalog = bytearray(64)
    pack_into("<BB2x24s2x2s", catalog, 0, 1, 0xef, LABEL, b"\x55\xaa")
    pack_into("<H", catalog, 28, -sum(unpack_from("<16H", catalog)) & 0xffff)
    pack_into("<B5xHI", catalog, 32, 0x88, ESP_SIZE // 512, ESP)
    out.seek(CATALOG * BLOCK)
    out.write(catalog)
    for block, order in [(LITTLE_PATH, "<"), (BIG_PATH, ">")]:
        out.seek(block * BLOCK)
        out.write(pack(order + "BBIH2x", 1, 0, ROOT, 1))
    out.seek(ROOT * BLOCK)
    out.write(directory)


def write_iso(installer, payload, output, arch):
    if output.exists() and (output.samefile(installer) or output.samefile(payload)):
        raise ValueError("output must differ from input files")
    size = payload.stat().st_size
    if not 0 < size < 1 << 32 or size % BLOCK:
        raise ValueError("invalid payload size for a single ISO extent")
    with installer.open("rb") as source:
        app = source.read(ESP_SIZE)
    header = fat_header(app, arch)
    with tempfile.NamedTemporaryFile(dir=output.parent, delete=False) as out:
        path = Path(out.name)
        try:
            write_directory(out, size)
            out.seek(ESP * BLOCK)
            out.write(header)
            out.write(app)
            out.seek(PAYLOAD_OFFSET)
            with payload.open("rb") as source:
                for pos in range(0, size, 1 << 20):
                    n = min(size - pos, 1 << 20)
                    chunk = source.read(n)
                    if len(chunk) != n:
                        raise ValueError("truncated payload")
                    out.write(chunk)
                if source.read(1):
                    raise ValueError("payload grew while packing")
            out.flush()
            path.replace(output)
        finally:
            path.unlink(missing_ok=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--arch", choices=MACHINES, required=True)
    parser.add_argument("installer", type=Path)
    parser.add_argument("payload", type=Path)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    try:
        write_iso(args.installer, args.payload, args.output, args.arch)
    except (OSError, ValueError) as error:
        parser.error(str(error))
