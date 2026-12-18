"""Reserve file slots for native boot. Do not embed any userland bytes."""
import argparse
from pathlib import Path
from runpy import run_path

pack = run_path(str(Path(__file__).resolve().parents[2] / "Tools/pack-world.py"))


def build(src):
    header, entry = pack["HEADER"], pack["ENTRY"]
    magic, machine, count, length = header.unpack_from(src)
    if magic != b"SBD1" or machine not in (183, 62) or length != len(src) or not 0 < count < 128:
        raise ValueError("invalid world manifest")
    files = {}
    for i in range(count):
        n, start, size, name = entry.unpack_from(src, header.size + i * entry.size)
        if not 1 < n <= len(name) or not size or start + size > length:
            raise ValueError("invalid world entry")
        files[name[:n].decode("ascii")] = bytes(size)
    files["/etc/hostname"] = bytes(len(b"swiftbsd-native\n"))
    return pack["pack"](machine, files)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("world", type=Path)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    args.output.write_bytes(build(args.world.read_bytes()))
