"""Verify the three site files, the motd link and every distribution entry."""
from contextlib import ExitStack
from mmap import ACCESS_READ, mmap
from pathlib import Path
import stat
from struct import Struct
import sys


def index(image):
    header = Struct("<4sIIIII")
    entry = Struct("<8I2H3I")
    magic, machine, size, count, table, strings = header.unpack_from(image)
    if (magic != b"SBF1" or size != len(image) or table + count * entry.size != strings
            or not header.size <= table <= strings <= size):
        raise ValueError("Bad base image index")
    rows = {}
    names = []
    for i in range(count):
        row = entry.unpack_from(image, table + i * entry.size)
        name, length = row[7:9]
        if name < strings or name + length > size:
            raise ValueError("Path outside string table")
        path = image[name:name + length]
        if path in rows:
            raise ValueError(f"Duplicate name {path!r}")
        rows[path] = row
        names.append(path)

    def describe(row):
        parent, inode, mode, uid, gid, links, mtime, _, _, _, start, children, length = row
        if parent >= count or not 1024 <= inode < count + 1024:
            raise ValueError("Bad inode or parent")
        meta = names[parent], names[inode - 1024], mode, uid, gid, links, mtime
        if stat.S_ISDIR(mode):
            if start + children > count:
                raise ValueError("Child index outside table")
            return meta, frozenset(names[start:start + children])
        if start < header.size or start + length > table:
            raise ValueError("File contents outside payload")
        return meta, (start, length)

    return machine, {name: describe(row) for name, row in rows.items()}


def check(stock, installed):
    base_arch, before = index(stock)
    site_arch, after = index(installed)
    additions = {b"/etc/rc.conf", b"/etc/fstab", b"/etc/resolv.conf", b"/etc/motd"}
    if (base_arch != site_arch or additions & before.keys()
            or after.keys() != before.keys() | additions):
        raise ValueError("Unexpected differences in site image paths or architecture")

    # The packer appends local data after the complete distribution payload.
    # Verify payload positions, hard-link targets, parents and all mode bits.
    for path, (metadata, content) in before.items():
        if path == b"/etc":
            content = content | additions
        if after[path] != (metadata, content):
            raise ValueError(f"Changed distribution entry {path!r}")
    payload_end = Struct("<4sIIIII").unpack_from(stock)[4]
    for offset in range(24, payload_end, 1 << 20):
        end = min(offset + (1 << 20), payload_end)
        if stock[offset:end] != installed[offset:end]:
            raise ValueError(f"Distribution payload differs near byte {offset}")

    for path in additions:
        metadata, (offset, length) = after[path]
        if path == b"/etc/motd":
            expected = b"/var/run/motd"
            mode = stat.S_IFLNK | 0o777
        else:
            expected = Path("Config", path.decode().split("/")[-1]).read_bytes()
            mode = stat.S_IFREG | 0o644
        if (metadata != (b"/etc", path, mode, 0, 0, 1, 0)
                or offset < payload_end or installed[offset:offset + length] != expected):
            raise ValueError(f"Unexpected local configuration {path!r}")
    print(f"PASS machine {base_arch} preserved {len(before)} entries "
          "and added only rc.conf, fstab, resolv.conf and the motd link")


if __name__ == "__main__":
    if len(sys.argv) != 3:
        sys.exit("usage: verify-site.py base.img site.img")
    with ExitStack() as stack:
        files = [stack.enter_context(open(path, "rb")) for path in sys.argv[1:]]
        check(*(stack.enter_context(mmap(file.fileno(), 0, access=ACCESS_READ)) for file in files))
