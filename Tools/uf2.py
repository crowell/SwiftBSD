"""Package a XIAO nRF52840 application for the S140 v7 UF2 bootloader."""
import argparse
from pathlib import Path
import struct

# Use the S140 v7 app base and stop at the end of the flash range exported
# by the factory XIAO-SENSE 0.6.2 bootloader. Keep app data and DFU intact.
START, END = 0x27000, 0xEA000
FAMILY = 0xADA52840
PAYLOAD = 256


def encode(image):
    if not 8 <= len(image) <= END - START:
        raise ValueError("image size outside XIAO application partition")
    stack, reset = struct.unpack_from("<II", image)
    if stack % 8 or not 0x20000000 < stack <= 0x20040000:
        raise ValueError("invalid initial stack pointer")
    if reset % 2 != 1 or not START + 8 <= reset < START + len(image):
        raise ValueError("expected Thumb reset vector in application linked at 0x27000")

    blocks = (len(image) + PAYLOAD - 1) // PAYLOAD
    output = bytearray()
    for index in range(blocks):
        offset = index * PAYLOAD
        data = image[offset:offset + PAYLOAD].ljust(PAYLOAD, b"\xff")
        # UF2 family-ID flag, 32-byte header, 476-byte data area, end marker.
        output += struct.pack("<8I476sI", 0x0A324655, 0x9E5D5157, 0x2000,
                              START + offset, PAYLOAD, index, blocks, FAMILY,
                              data, 0x0AB16F30)
    return output


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", type=Path)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    try:
        args.output.write_bytes(encode(args.binary.read_bytes()))
    except (OSError, ValueError) as error:
        parser.error(str(error))
