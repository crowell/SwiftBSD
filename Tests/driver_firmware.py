"""Verify an optional AX200 fixture and embed it as read-only test data."""
import argparse
import hashlib
import os
from pathlib import Path
import tempfile
from urllib.request import urlopen

NAME = "iwlwifi-cc-a0-77.ucode"
URL = f"https://gitlab.com/kernel-firmware/linux-firmware/-/raw/20250109/{NAME}"
SHA256 = "945babfcd3cc55ab453445ad1ae6ab15808c567d7ec265ac595eae6936ada003"
SIZE = 1367504


def prepare(args):
    image = args.directory / NAME
    download = args.fetch and not image.is_file()
    if download:
        with urlopen(URL, timeout=60) as response:
            data = response.read(SIZE + 1)
    elif image.is_file():
        with image.open("rb") as source:
            data = source.read(SIZE + 1)
    else:
        raise ValueError(f"Missing {image}. Run make fetch-driver-firmware to download it.")
    if len(data) != SIZE or hashlib.sha256(data).hexdigest() != SHA256:
        raise ValueError(f"Wrong AX200 fixture. Expected {NAME} from linux-firmware 20250109.")
    if download:
        image.parent.mkdir(parents=True, exist_ok=True)
        with tempfile.NamedTemporaryFile(dir=image.parent, delete=False) as tmp:
            tmp.write(data)
        os.replace(tmp.name, image)
    if args.fetch:
        print(f"Verified {image}")
        return

    # Only the optional contract tests include this data. The driver and
    # Swift kernel objects never embed it or perform a firmware upload.
    out = args.directory / "ax200/include/ax200_sample.inc"
    out.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(mode="w", dir=out.parent, delete=False) as tmp:
        tmp.write("static const unsigned char ax200[] =\n")
        for pos in range(0, SIZE, 64):
            row = data[pos:pos + 64].hex(" ", 1).replace(" ", "\\x")
            tmp.write(f'"\\x{row}"\n')
        tmp.write(";\n")
    os.replace(tmp.name, out)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=Path)
    parser.add_argument("--fetch", action="store_true", help="download the pinned firmware if absent")
    try:
        prepare(parser.parse_args())
    except (OSError, ValueError) as error:
        parser.exit(1, f"{error}\n")
