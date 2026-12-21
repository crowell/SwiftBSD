"""Check XIP addresses before embedding the exact rescue ELF in firmware."""
from pathlib import Path
import struct
import sys


def verify(path):
    data = path.read_bytes()
    base = 0x40000
    ram = 0x20038000
    if not 256 <= len(data) <= 32768 or data[:7] != b'\x7fELF\x01\x01\x01':
        raise ValueError(f"{path}: expected a 32 KiB or smaller ELF32")
    _, etype, machine, _, entry, ph, _, _, _, stride, count = struct.unpack_from("<16sHHIIIIIHHH", data)
    if (etype, machine, entry, stride, count) != (2, 40, base+257, 32, 2):
        raise ValueError(f"{path}: bad ARM executable or entry address")
    for i, (addr, limit, flags) in enumerate(((base+256, 32768-256, 5), (ram, 4096, 6))):
        kind, off, va, pa, n, mem, perm, _ = struct.unpack_from("<8I", data, ph+stride*i)
        if (kind != 1 or va != addr or pa != base+off or perm != flags or
                n > mem or not 0 < mem <= limit or off+n > len(data) or (i == 1 and n)):
            raise ValueError(f"{path}: invalid XIP load segment {i}")


if __name__ == "__main__":
    if len(sys.argv) != 2:
        raise SystemExit("expected rescue.elf")
    verify(Path(sys.argv[1]))
    print('.section .rescue,"a"')
    print(f'.incbin "{sys.argv[1]}"')
