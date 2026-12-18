"""Check all disk formats, then pass the serial images to Swift driver tests."""
import fcntl
import os
from pathlib import Path
import runpy
import struct
import subprocess
import sys
import tarfile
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


def verify_copy(path, old_offset, slot, body, gen, label):
    """A legacy snapshot must keep its slot and use the new block CRC scheme."""
    target = path.with_name(label + "-expanded.raw")
    before = path.stat().st_mtime_ns
    tool(path, "--desktop", "--expand-to", target, "--size-gib", "4")
    assert path.stat().st_mtime_ns == before
    assert target.stat().st_size == 4 << 30
    assert f"usable generation {gen}" in tool(target, "--desktop", "--check")
    bank = (2 << 30) + 512
    with target.open("r+b") as copy:
        copy.seek(bank)
        assert copy.read(8) == b"SBSDBNK7"
        copy.seek(bank + (1 + slot) * 512)
        record = copy.read(512)
        size, checksum, first = struct.unpack_from("<3Q", record, 32)
        assert size == len(body) and not record[5] and first * 65536 == old_offset
        expected = 0
        for start in range(0, size, 65536):
            block_crc = zlib.crc32(body[start:start + 65536])
            expected = zlib.crc32(struct.pack("<I", block_crc), expected)
        assert checksum == expected
        copy.seek(bank + 131041 * 512 + first * 65536)
        assert copy.read(size) == body
        # The older valid bank also survived the migration.
        copy.seek(-1, 1)
        copy.write(bytes([body[-1] ^ 1]))
    assert "usable generation 1" in tool(target, "--desktop", "--check")


def test_hardlinks(path, version, slots, pool=None):
    """Check all bits of parent IDs and a hard link to the last possible slot."""
    bank = path.stat().st_size // 2 + 512
    table = bytearray(slots * 512)
    last = slots + 31
    # Fill v7 with more than 65536 live names, including the last two indices.
    for i in range(1, slots - 2):
        name = str(i).encode()
        struct.pack_into("<BBB5xQ", table, i * 512, len(name), 0, 0, 0o600)
        table[i * 512 + 64:i * 512 + 64 + len(name)] = name
    parent = last - 1
    struct.pack_into("<BBB5xQ48x3s", table, (slots - 2) * 512, 3, 0, 1, 0o755, b"dir")
    # UF_HIDDEN in bytes 6..7 must survive migration alongside the high
    # parent byte. The link record stores only a reference to this inode.
    struct.pack_into("<BBBxHHQ48x4s", table, (slots - 1) * 512,
                     4, parent & 255, 0, parent >> 8, 0x8000, 0o644, b"file")
    struct.pack_into("<BBB53xQ4s", table, 0, 4, 0, 3, last, b"link")

    def write():
        header = struct.pack("<8sQQ", version, 7, (slots << 32) | zlib.crc32(table))
        with path.open("r+b") as disk:
            disk.seek(bank)
            disk.write((header + struct.pack("<Q", zlib.crc32(header))).ljust(512, b"\0"))
            disk.write(table)

    for target in (last + 1, 32, parent, last):
        struct.pack_into("<Q", table, 56, target)
        write()
        expected = 7 if target == last else 1
        assert f"usable generation {expected}" in tool(path, "--desktop", "--check")
    new = path.with_name(version.decode() + "-links.raw")
    tool(path, "--desktop", "--expand-to", new)
    assert new.stat().st_size == 16 << 30
    assert "usable generation 7" in tool(new, "--desktop", "--check")
    with new.open("rb") as copy:
        copy.seek((8 << 30) + 1024)
        assert copy.read(len(table)) == table
    if pool is not None:
        subprocess.run([pool, new, "--high"], check=True)
    # Recomputed directory and bank CRCs cannot authorize unknown flags.
    table[(slots - 1) * 512 + 6] = 2  # UF_IMMUTABLE is not supported.
    write()
    assert "usable generation 1" in tool(path, "--desktop", "--check")
    table[(slots - 1) * 512 + 6] = 0
    # V7 uses only bit zero of byte 5. Earlier pooled formats reserve it.
    table[5] = 2 if version == b"SBSDBNK7" else 1
    write()
    assert "usable generation 1" in tool(path, "--desktop", "--check")
    table[5] = 0
    # A parent cycle invalidates the candidate even with a correct CRC.
    table[(slots - 2) * 512 + 1] = parent & 255
    struct.pack_into("<H", table, (slots - 2) * 512 + 4, parent >> 8)
    write()
    assert "usable generation 1" in tool(path, "--desktop", "--check")
    rescued = path.with_name(version.decode() + "-rescued.raw")
    tool(path, "--expand-to", rescued)
    assert "usable generation 1" in tool(rescued, "--desktop", "--check")
    with rescued.open("rb") as copy:
        copy.seek((8 << 30) + 512)
        assert copy.read(512) == bytes(512)


def test_directory_upgrade(root, pool):
    """Two releases and the same v7 volume, with children before their parents."""
    packer = runpy.run_path(str(TOOL.with_name("pack-base.py")))

    def image(filename, *extra):
        nodes = {}
        for name in ("/", "/usr", "/usr/local", "/usr/local/share", *extra):
            member = tarfile.TarInfo("." if name == "/" else "." + name)
            member.type, member.mode = tarfile.DIRTYPE, 0o755
            nodes[name.encode()] = packer["Node"](member)
        path = Path(root, filename)
        with path.open("wb") as out:
            out.write(bytes(packer["HEADER"].size))
            packer["finish"](183, nodes, out)
        return path

    before = image("before.img")
    # Also move the index of the existing /usr/local/share.
    after = image("after.img", "/bin", "/usr/local/share/licenses", "/usr/local/share/licenses/pkg")
    path = Path(root, "upgrade.raw")
    tool(path, "--desktop", "--size-gib", "4")
    # Leave an intact, older bank available. Incompatibility must refuse
    # to mount instead of serving stale data that can overwrite the latest.
    with path.open("r+b") as disk:
        disk.seek(512)
        previous = disk.read(4 * 512)
        disk.seek((2 << 30) + 512)
        disk.write(previous)
    for case in ("merge", "mode", "uid", "gid", "flags", "file", "nested-file",
                 "duplicate", "duplicate-dir"):
        table = bytearray(5 * 512)

        def entry(index, name, parent, directory=False, *, uid=0, gid=0, flags=0, data=b""):
            offset = (index - 32) * 512
            base = parent if isinstance(parent, bytes) else b""
            mode = 0o755 if directory else 0o644
            if case == "mode" and index == 35:
                mode = 0o700
            digest = zlib.crc32(struct.pack("<I", zlib.crc32(data))) if data else 0
            struct.pack_into("<BBBB2xH6Q", table, offset, len(name), 0 if base else parent,
                             directory, len(base), flags, mode, uid, gid, len(data), digest,
                             index - 32 if data else 0)
            table[offset + 64:offset + 64 + len(name)] = name
            table[offset + 384:offset + 384 + len(base)] = base

        top = 0 if case == "file" else 36
        entry(32, b"README", top, data=b"A")
        entry(33, b"COPYING", 36 if case == "nested-file" else 35, data=b"B")
        if case == "duplicate":
            entry(34, b"COPYING", b"/usr/local/share/licenses/pkg")
        if case == "duplicate-dir":
            # Slot 34 merges before slot 35 moves. Keep it indexed until all moves finish.
            entry(34, b"pkg", b"/usr/local/share/licenses", True)
        entry(35, b"pkg", top, case != "nested-file", flags=0x8000 if case == "flags" else 0)
        entry(36, b"licenses", b"/usr/local/share", case != "file",
              uid=42 if case == "uid" else 0, gid=42 if case == "gid" else 0)
        header = struct.pack("<8sQQ", b"SBSDBNK7", 2, 5 << 32 | zlib.crc32(table))
        with path.open("r+b") as disk:
            disk.seek(512)
            disk.write((header + struct.pack("<Q", zlib.crc32(header))).ljust(512, b"\0"))
            disk.write(table)
            for i, data in enumerate((b"A", b"B")):
                disk.seek((2 + 131040) * 512 + i * 65536)
                disk.write(data)
        subprocess.run([pool, path, before, after, case, "--directory-upgrade"], check=True)
    print("Expanded v7 base directory upgrades and collision checks passed")


def test_large(root, pool):
    for invalid in ("-1", "0", "3", "4.5", "65", "18446744073709551615"):
        path = Path(root, "invalid.raw")
        tool(path, "--desktop", "--size-gib", invalid, ok=False)
        assert not path.exists()
    for gib in (4, 5, 64):
        path = Path(root, f"large-{gib}.raw")
        tool(path, "--desktop", "--size-gib", str(gib))
        size = gib << 30
        assert path.stat().st_size == size and path.stat().st_blocks * 512 < 1 << 20
        with path.open("rb") as image:
            assert image.read(512) == b"SwiftBSD Data v7" + struct.pack("<Q", size // 512) + bytes(488)
            tag, gen, payload, _ = struct.unpack("<8sQQQ", image.read(32))
            assert (tag, gen, payload >> 32) == (b"SBSDBNK7", 1, 3)
        modified = path.stat().st_mtime_ns
        tool(path, "--desktop", "--size-gib", "16")
        assert path.stat().st_size == size and path.stat().st_mtime_ns == modified
        tool(path, "--desktop", "--check")
        tool(path, "--packages", "--check", ok=False)
        if gib == 4:
            if pool is not None:
                subprocess.run([pool, path], check=True)
                subprocess.run([pool, path, "--link"], check=True)
                subprocess.run([pool, path, "--quota"], check=True)
                subprocess.run([pool, path, "--mapped-growth"], check=True)
                subprocess.run([pool, path, "--dirty-move"], check=True)
                subprocess.run([pool, path, "--stream"], check=True)
                subprocess.run([pool, path, "--tail"], check=True)
                subprocess.run([pool, path, "--mirror"], check=True)
                test_directory_upgrade(root, pool)
            test_hardlinks(path, b"SBSDBNK7", 131040, pool)
        if gib == 64:
            test_pool(path, b"SBSDBNK7", 131040)
            tool(path, "--expand-to", Path(root, "shrink.raw"), "--size-gib", "4", ok=False)
    # Refuse unsafe paths and leave every source and destination alone.
    old = Path(root, "large-5.raw")
    alias = Path(root, "alias.raw")
    new = Path(root, "new.raw")
    tool(old, "--expand-to", old, ok=False)
    alias.symlink_to(old.name)
    tool(alias, "--expand-to", new, ok=False)
    tool(old, "--expand-to", alias, ok=False)
    alias.unlink()
    os.link(old, alias)
    tool(old, "--expand-to", new, ok=False)
    alias.unlink()
    with old.open("r+b") as disk:
        fcntl.lockf(disk, fcntl.LOCK_EX | fcntl.LOCK_NB)
        tool(old, "--expand-to", new, ok=False)
        fcntl.lockf(disk, fcntl.LOCK_UN)
        disk.truncate(6 << 30)
        tool(old, "--desktop", "--check", ok=False)
        disk.truncate(5 << 30)
        disk.seek(512)
        disk.write(bytes(512))
    tool(old, "--expand-to", new, ok=False)
    assert not new.exists() and not list(Path(root).glob(".swiftbsd-*"))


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
        verify_copy(path, payload - bank - 321 * 512, 318, body, 2, "legacy")
        # Damage only the last byte of the valid extent.
        disk.seek(payload + len(body) - 1)
        disk.write(b"\0")
        disk.flush()
        assert "usable generation 1" in tool(path, "--desktop", "--check")


def test_pool(path, magic, limit):
    # Reserve the full directory but checksum just its populated prefix.
    # Exercise the last record and the last two blocks across a short tail.
    bank = path.stat().st_size // 2 + 512
    capacity = (path.stat().st_size // 1024 - 131042) // 128 if magic == b"SBSDBNK7" else 11776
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
        if magic != b"SBSDBNK7":
            verify_copy(path, (capacity - 2) * 65536, limit - 1, data + b"x", 3, magic.decode())
        disk.seek(payload + len(data))
        disk.write(b"y")
        disk.flush()
        assert "usable generation 1" in tool(path, "--desktop", "--check")


def test_overlays(path, desktop):
    # A valid CRC does not confer permission to replace arbitrary release
    # files. The console profile still accepts only the login shell list.
    flag, version, count = ("--desktop", b"3", 320) if desktop else ("--packages", b"2", 128)
    tool(path, flag)
    with path.open("r+b") as disk:
        def check(name, valid, *, kind=0, mode=0o644, uid=0, gid=0, parent=b"/etc", alias=False):
            records = bytearray(count * 512)
            struct.pack_into("<BBBB4xQQQ", records, 0, len(name), 0, kind, len(parent), mode, uid, gid)
            records[64:64 + len(name)] = name
            records[384:384 + len(parent)] = parent
            if alias:
                struct.pack_into("<BBB53xQ4s", records, 512, 4, 0, 3, 32, b"link")
            header = struct.pack("<8sQQ", b"SBSDBNK" + version, 1, zlib.crc32(records))
            disk.seek(512)
            disk.write((header + struct.pack("<Q", zlib.crc32(header))).ljust(512, b"\0"))
            disk.write(records)
            disk.flush()
            tool(path, flag, "--check", ok=valid)

        check(b"shells", True)
        check(b"shells", False, kind=1)
        check(b"shells.new", False)
        check(b"rc.conf", False)
        for name in (b"passwd", b"pwd.db", b"pwd.db.tmp", b"group", b"group.12Axyz", b"pw.12Axyz.orig"):
            check(name, desktop)
        for name in (b"master.passwd", b"spwd.db", b"spwd.db.tmp", b"pw.12Axyz"):
            check(name, desktop, mode=0o600)
            check(name, False)
        check(b"group", False, uid=1000)
        check(b"pwd.db", False, gid=1)
        check(b"passwd", False, mode=0o666)
        check(b"passwd", False, kind=1)
        check(b"passwd", False, alias=True)
        check(b"pw.abc_ef", False, mode=0o600)
        check(b"pw.abcdef.extra", False)
        check(b"lib", desktop, kind=1, parent=b"/var")
        check(b"lib", False, parent=b"/var")
        check(b"shadow", False, kind=1, parent=b"/var")
        check(b"fontconfig", desktop, kind=1, parent=b"/var/cache")
        check(b"dbus", desktop, kind=1, parent=b"/var/db")
        check(b"cups", desktop, kind=1, parent=b"/var/spool")
        check(b"cups", False, parent=b"/var/spool")
        check(b"dbus", False, kind=1, parent=b"/var/../etc")


def test(driver, pool=None):
    with tempfile.TemporaryDirectory(dir=".build") as root:
        test_large(root, pool)
        test_overlays(Path(root, "shells-v2.raw"), False)
        test_overlays(Path(root, "shells-v3.raw"), True)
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
        test_pool(v3, b"SBSDBNK6", 8192)
        test_hardlinks(v3, b"SBSDBNK6", 8192)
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
            assert "usable generation 2" in tool(v2, "--packages")
            # Damage the last payload byte, preserving the header and table.
            disk.seek((160 << 20) + 130 * 512 + (9 << 20) - 1)
            disk.write(b"\0")
            disk.flush()
            assert "usable generation 1" in tool(v2, "--packages", "--check")
            assert "usable generation 1" in tool(v2, "--packages")
            disk.seek(512)
            disk.write(bytes(512))
            disk.flush()
            modified = v2.stat().st_mtime_ns
            tool(v2, "--packages", ok=False)
            assert v2.stat().st_mtime_ns == modified
    print("Package disk format and image preservation tests passed")


if __name__ == "__main__":
    test(*sys.argv[1:])
