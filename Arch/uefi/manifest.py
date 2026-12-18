"""Compile the optical payload checksums and disk geometry into the EFI installer."""
import argparse
from pathlib import Path
import runpy
import struct
import tempfile
import zlib

from iso import PAYLOAD_OFFSET
from pack import partition_tables

MIB = 1 << 20
GIB_SECTORS = 1 << 21
DATA_LBA = GIB_SECTORS - 2048
DATA = runpy.run_path(str(Path(__file__).resolve().parents[2] / "Tools/data-disk.py"))


def geometry(size, serial, gib):
    if not 5 <= gib <= 65:
        raise ValueError("unsupported target disk size")
    return partition_tables(gib * GIB_SECTORS, 2048, size // 512 - 2048, serial,
                            (DATA_LBA, (gib - 1) * GIB_SECTORS))


def initializer(data):
    return "{" + ",".join(map(str, data)) + "}"


def emit(path, output):
    size = path.stat().st_size
    if not 80 * MIB <= size <= 1024 * MIB or size % (16 * MIB):
        raise ValueError("EFI system partition must fit in the first GiB")
    with path.open("rb") as src:
        src.seek(MIB + 67)
        serial, = struct.unpack("<I", src.read(4))
        first, last = partition_tables(size // 512, 2048, size // 512 - 2048, serial)
        src.seek(0)
        if src.read(len(first)) != first:
            raise ValueError("unexpected primary GPT")
        src.seek(-len(last), 2)
        if src.read() != last:
            raise ValueError("unexpected backup GPT")
        src.seek(0)
        sums = [zlib.crc32(src.read(MIB)) for _ in range(size // MIB)]
    # Generate the same empty directory and snapshot that the raw disk uses.
    # Only the size field in its 512-byte identity depends on target capacity.
    with tempfile.TemporaryDirectory(dir=output.parent) as tmp:
        data = Path(tmp) / "template.raw"
        DATA["prepare"](data, DATA["desktop_format"](4))
        with data.open("rb") as src:
            seed = src.read(5 * 512)
    with output.open("w") as out:
        print("#include <stdint.h>", file=out)
        print(f"enum {{ cd_lba = {PAYLOAD_OFFSET // 2048}, data_lba = {DATA_LBA} }};", file=out)
        print("static const uint32_t checksums[] =", initializer(sums), ";", file=out)
        print("static const uint8_t seed[] =", initializer(seed), ";", file=out)
        # Only non-padding bytes are needed. Both GPT arrays are identical.
        print("static const struct { uint8_t primary[1280], backup[92]; } tables[] = {", file=out)
        for gib in range(5, 66):
            primary, backup = geometry(size, serial, gib)
            print("{" + initializer(primary[:1280]) + "," + initializer(backup[-512:-420]) + "},", file=out)
        print("};", file=out)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("image", type=Path)
    parser.add_argument("header", type=Path)
    args = parser.parse_args()
    emit(args.image, args.header)
