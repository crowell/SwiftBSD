"""Check all three disk formats, then pass the serial images to Swift driver tests."""
from pathlib import Path
import struct
import subprocess
import sys
import tempfile
import zlib

TOOL = Path(__file__).resolve().parents[1] / "Tools/data-disk.py"


def tool(path, *args, ok=True):
    result = subprocess.run([sys.executable, TOOL, path, *args], text=True, capture_output=True)
    if (result.returncode == 0) != ok:
        raise AssertionError(f"Unexpected result for {path} {args}: {result.stdout} {result.stderr}")
    return result.stdout


def publish(disk, table, target, kind=2):
    """Independently encode a v2 bank with a full slot and a candidate link."""
    bank = (160 << 20) + 512
    records = bytearray(table)
    # Carry the bootstrap symlinks into the newly authored bank.
    for n in range(128):
        if records[512 * n + 2] == 2:
            disk.seek(130 * 512 + (n << 20))
            link = disk.read(512)
            disk.seek(bank + 129 * 512 + (n << 20))
            disk.write(link)
    data = bytes(range(256)) * 4096
    for n, name, typ, body in ((8, b"tool", 0, data), (95, b"alias", kind, target)):
        struct.pack_into("<BBB5x5Q16x8s", records, n * 512, len(name), 32, typ,
                         0o755, 0, 0, len(body), zlib.crc32(body), name)
        disk.seek(bank + 129 * 512 + (n << 20))
        disk.write(body)
    header = struct.pack("<8sQQ", b"SBSDBNK2", 2, zlib.crc32(records))
    disk.seek(bank)
    disk.write((header + struct.pack("<Q", zlib.crc32(header))).ljust(512, b"\0"))
    disk.write(records)
    disk.flush()


def test_extents(path):
    # Keep the untouched, pre-extension generation as a fallback. Construct
    # a valid second snapshot using the final large-file extent, then
    # corrupt one field at a time while recalculating the directory CRC.
    bank = (768 << 20) + 512
    payload = bank + 321 * 512 + (640 << 20) + 5 * (16 << 20)
    body = bytes(range(256)) * 65536
    with path.open("r+b") as disk:
        disk.seek(1024)
        table = bytearray(disk.read(320 * 512))
        disk.seek(payload)
        disk.write(body)
        checksum = zlib.crc32(body)
        for extent, size, duplicate, valid in (
                (6, len(body), True, False), (0, len(body), False, False),
                (7, len(body), False, False), (6, len(body) + 1, False, False),
                (6, 0, False, False), (6, len(body), False, True)):
            records = bytearray(table)
            for i in range(1 + int(duplicate)):
                struct.pack_into("<BBB2xB2x5Q16xB", records, (318 + i) * 512,
                                 1, 0, 0, extent, 0o644, 0, 0, size, checksum, 65 + i)
            header = struct.pack("<8sQQ", b"SBSDBNK3", 2, zlib.crc32(records))
            disk.seek(bank)
            disk.write((header + struct.pack("<Q", zlib.crc32(header))).ljust(512, b"\0"))
            disk.write(records)
            disk.flush()
            expected = 2 if valid else 1
            assert f"usable generation {expected}" in tool(path, "--check", "--desktop")
        # Damage only the last byte of the valid extent.
        disk.seek(payload + len(body) - 1)
        disk.write(b"\0")
        disk.flush()
        assert "usable generation 1" in tool(path, "--desktop", "--check")


def test_pool(path, magic, limit):
    # Reserve the full directory but checksum just its populated prefix.
    # Exercise the last record and the last two blocks across a short tail.
    bank = (768 << 20) + 512
    capacity = 11776
    data = bytes(range(256)) * 256
    digest = zlib.crc32(struct.pack("<II", zlib.crc32(data), zlib.crc32(b"x")))
    payload = bank + (limit + 1) * 512 + (capacity - 2) * 65536
    with path.open("r+b") as disk:
        disk.seek(payload)
        disk.write(data + b"x")
        for slots, extent, overlap, valid in (
                (limit, capacity - 2, True, False), (limit, capacity - 1, False, False),
                (limit, 2**64 - 1, False, False), ((limit + 1), 0, False, False),
                (4, capacity - 2, False, True), (limit, capacity - 2, False, True)):
            table = bytearray(slots * 512)
            for i in range(1 + int(overlap)):
                struct.pack_into("<BBB5x6Q8xB", table, (slots - 1 - i) * 512,
                                 1, 0, 0, 0o644, 0, 0, len(data) + 1, digest, extent, 65 + i)
            header = struct.pack("<8sQQ", magic, 3, (slots << 32) | zlib.crc32(table))
            disk.seek(bank)
            disk.write((header + struct.pack("<Q", zlib.crc32(header))).ljust(512, b"\0"))
            disk.write(table)
            disk.flush()
            expected = 3 if valid else 1
            assert f"usable generation {expected}" in tool(path, "--desktop", "--check")
        disk.seek(payload + len(data))
        disk.write(b"y")
        disk.flush()
        assert "usable generation 1" in tool(path, "--desktop", "--check")


def test_shell_list(path, desktop):
    # A single writable regular file must not authorize other /etc paths,
    # even with valid directory and header checksums.
    flag, version, count = ("--desktop", b"3", 320) if desktop else ("--packages", b"2", 128)
    tool(path, flag)
    with path.open("r+b") as disk:
        for name, kind, valid in ((b"shells", 0, True), (b"shells", 1, False),
                                  (b"passwd", 0, False), (b"shells.new", 0, False)):
            records = bytearray(count * 512)
            struct.pack_into("<BBBB4xQ", records, 0, len(name), 0, kind, 4, 0o644)
            records[64:64 + len(name)] = name
            records[384:388] = b"/etc"
            header = struct.pack("<8sQQ", b"SBSDBNK" + version, 1, zlib.crc32(records))
            disk.seek(512)
            disk.write((header + struct.pack("<Q", zlib.crc32(header))).ljust(512, b"\0"))
            disk.write(records)
            disk.flush()
            tool(path, flag, "--check", ok=valid)


def test(driver, pool=None):
    with tempfile.TemporaryDirectory(dir=".build") as root:
        test_shell_list(Path(root, "shells-v2.raw"), False)
        test_shell_list(Path(root, "shells-v3.raw"), True)
        v1, v2 = (Path(root, f"v{n}.raw") for n in (1, 2))
        v3 = Path(root, "xfce.raw")
        tool(v3, "--desktop")
        assert v3.stat().st_size == 1536 << 20
        tool(v3, "--packages", ok=False)
        tool(v3, "--check", "--desktop")
        if pool is not None:
            subprocess.run([pool, v3], check=True)
        test_extents(v3)
        test_pool(v3, b"SBSDBNK4", 2048)
        test_pool(v3, b"SBSDBNK5", 8192)
        with v3.open("r+b") as disk:
            disk.seek((768 << 20) + 512)
            disk.write(bytes(512))
        tool(v1)
        tool(v1, "--desktop", ok=False)
        tool(v2, "--packages")
        tool(v2, "--desktop", ok=False)
        # A high-numbered writable directory rooted in the desktop image.
        # Check the parent extension byte and reject malformed overlay paths
        # even when the bank and directory checksums are valid.
        with v3.open("r+b") as disk:
            disk.seek(1024)
            table = bytearray(disk.read(320 * 512))
            for name, ok in ((b"/usr/local/lib", True), (b"/usr/local/../bin", False),
                             (b"/usr/locality", False), (b"/etc", False)):
                i = 300 * 512
                struct.pack_into("<BBBB4xQ", table, i, 1, 0, 1, len(name), 0o755)
                table[i + 64] = ord("x")
                table[i + 384:i + 384 + len(name)] = name
                struct.pack_into("<BBBBB3xQ", table, 301 * 512, 1, 76, 0, 0, 1, 0o644)
                table[301 * 512 + 64] = ord("y")
                header = struct.pack("<8sQQ", b"SBSDBNK3", 2, zlib.crc32(table))
                disk.seek(512)
                disk.write((header + struct.pack("<Q", zlib.crc32(header))).ljust(512, b"\0"))
                disk.write(table)
                disk.flush()
                tool(v3, "--desktop", "--check", ok=ok)
        assert v1.stat().st_size == 16 << 20 and v2.stat().st_size == 320 << 20
        # An existing image must not be upgraded or silently reinitialized.
        data = v1.read_bytes()
        tool(v1, "--packages", ok=False)
        assert v1.read_bytes() == data
        tool(v1, "--check")
        modified = v2.stat().st_mtime_ns
        tool(v2, ok=False)
        tool(v2, "--packages")
        assert v2.stat().st_mtime_ns == modified
        subprocess.run([driver, v1, v2], check=True)
        with v2.open("r+b") as disk:
            disk.seek(1024)
            table = disk.read(128 * 512)
            for target in (b"", b"a\0b", b"x" * 1024):
                publish(disk, table, target)
                assert "usable generation 1" in tool(v2, "--packages", "--check")
            publish(disk, table, b"tool", kind=3)
            assert "usable generation 1" in tool(v2, "--packages", "--check")
            publish(disk, table, b"x" * 1023)
            assert "usable generation 2" in tool(v2, "--packages", "--check")
            # Damage the last payload byte, preserving the header and table.
            disk.seek((160 << 20) + 130 * 512 + (9 << 20) - 1)
            disk.write(b"\0")
            disk.flush()
            assert "usable generation 1" in tool(v2, "--packages", "--check")
            disk.seek(512)
            disk.write(bytes(512))
            disk.flush()
            modified = v2.stat().st_mtime_ns
            tool(v2, "--packages", ok=False)
            assert v2.stat().st_mtime_ns == modified
    print("Package disk format and image preservation tests passed")


if __name__ == "__main__":
    test(*sys.argv[1:])
