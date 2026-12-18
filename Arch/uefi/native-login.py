"""Extract the native login SBF1 layout from a pinned site image.

The little-endian cut length precedes the SBF1 prefix and the table and
strings. The omitted range [cut, table) is filled from the boot filesystem.
"""
import argparse
import mmap
from pathlib import Path
import runpy
import stat
import struct
import tarfile
import tempfile

base = runpy.run_path(str(Path(__file__).resolve().parents[2] / "Tools/pack-base.py"))
HEADER, ENTRY = base["HEADER"], base["ENTRY"]
# bsdinstall appends host-specific ZFS settings to /etc/sysctl.conf.
# Retain the release copy in the read-only SwiftBSD login environment.
CONFIG = tuple(b"/etc/" + name.encode() for name in (*base["SITE_FILES"], "sysctl.conf"))
ROOTS = (b"/bin/", b"/sbin/", b"/lib/", b"/libexec/", b"/etc/", b"/root/",
         b"/usr/bin/", b"/usr/sbin/", b"/usr/lib/", b"/usr/libexec/",
         b"/usr/share/misc/", b"/usr/share/termcap/")
SKIP = (b"/usr/lib/debug/", b"/usr/lib/clang/", b"/usr/share/misc/magic",
        b"/usr/share/misc/pci_vendors")


# The installed desktop needs the FreeBSD repository trust roots, TLS
# certificates, locale data and iconv tables as well as its local packages.
DESKTOP = (b"/usr/local/", b"/packages/", b"/usr/share/locale/", b"/usr/share/i18n/",
           b"/usr/share/keys/", b"/usr/share/certs/", b"/usr/share/zoneinfo/")


def selected(path, length):
    # Keep the base utilities, runtime libraries and rc files. Avoid other
    # datasets, development archives, toolchain libraries and large databases.
    # The login smoke test runs /rescue/echo. All rescue names cost just
    # one binary slot because they share the same executable inode.
    if path.startswith(b"/rescue/"):
        return True
    return ((path.startswith(ROOTS) or path == b"/usr/share/zoneinfo/UTC")
            and not path.startswith(SKIP) and not path.endswith((b".a", b".o"))
            and length <= 8 << 20)


def entries(image):
    if len(image) < HEADER.size:
        raise ValueError("truncated SBF1 image")
    magic, machine, size, count, table, strings = HEADER.unpack_from(image)
    if (magic != b"SBF1" or machine not in base["ARCHIVES"].values() or size != len(image)
            or not HEADER.size <= table < strings < size < base["LIMIT"]
            or table + count * ENTRY.size != strings):
        raise ValueError("invalid SBF1 site image")
    records = []
    for row in ENTRY.iter_unpack(image[table:strings]):
        offset, length = row[7:9]
        if not strings <= offset < offset + length <= size or not 1024 <= row[1] < 1024 + count:
            raise ValueError("invalid SBF1 path or inode")
        path = image[offset:offset + length]
        records.append((path, row))

    return machine, table, records


def layout(image, *, desktop=False):
    machine, table, records = entries(image)
    # The desktop release adds a local hostname alias to /etc/hosts.
    config = (*CONFIG, b"/etc/hosts") if desktop else CONFIG
    nodes = {}
    prefix = bytearray(HEADER.size)
    for index, (path, row) in enumerate(records):
        mode, start, length = row[2], row[10], row[12]
        if stat.S_ISREG(mode) and not selected(path, length) and not (
                desktop and path.startswith(DESKTOP)):
            continue
        name = b"." if path == b"/" else b"." + path
        if base["absolute"](name.decode("utf-8", "surrogateescape")) != path or path in nodes:
            raise ValueError(f"bad SBF1 path {path!r}")
        info = tarfile.TarInfo(name.decode("utf-8", "surrogateescape"))
        info.mode, info.uid, info.gid, info.mtime = mode & 0o7777, row[3], row[4], row[6]
        node = nodes[path] = base["Node"](info)
        if stat.S_ISDIR(mode):
            info.type = tarfile.DIRTYPE
            continue
        if not HEADER.size <= start <= start + length <= table:
            raise ValueError(f"invalid file slot {path!r}")
        node.size = length
        if stat.S_ISLNK(mode):
            if not 0 < length < 1024 or b"\0" in image[start:start + length]:
                raise ValueError(f"invalid symbolic link {path!r}")
            info.type = tarfile.SYMTYPE
            node.start = len(prefix)
            prefix += image[start:start + length]
        elif not stat.S_ISREG(mode):
            raise ValueError(f"unsupported mode for {path!r}")
        elif row[1] != 1024 + index:
            canonical, target = records[row[1] - 1024]
            if target[1] != row[1] or target[10:] != row[10:] or not stat.S_ISREG(target[2]):
                raise ValueError(f"invalid hard link {path!r}")
            info.type = tarfile.LNKTYPE
            info.linkname = "." + canonical.decode("utf-8", "surrogateescape")
        else:
            node.start = start

    # Copy local settings and the release sysctl.conf. Other regular files, including
    # the install-time hostname marker, come from UFS2 or ZFS at boot.
    for path in config:
        node = nodes.get(path)
        if node is None or not node.member.isfile() or node.size > base["SITE_LIMIT"]:
            raise ValueError(f"missing or invalid site config {path!r}")
        prefix += bytes(-len(prefix) % 4096)
        start, node.start = node.start, len(prefix)
        prefix += image[start:start + node.size]
    name = b"/etc/hostname"
    if name in nodes:
        raise ValueError("hostname must be supplied by the installer")
    info = tarfile.TarInfo("./etc/hostname")
    info.mode = 0o644
    nodes[name] = base["Node"](info, size=len(b"swiftbsd-native\n"))

    prefix += bytes(-len(prefix) % 4096)
    cut = offset = len(prefix)
    for path, node in nodes.items():
        if node.member.isfile() and path not in config:
            offset += -offset % 4096
            node.start = offset
            offset += node.size
    if offset >= base["LIMIT"]:
        raise ValueError("native login file slots exceed SBF1 limit")

    # Reuse pack-base's canonical hard-link indices, sorted directory order
    # and link counts. The regular file slots form a sparse hole, never read.
    with tempfile.TemporaryFile() as virtual:
        virtual.write(prefix)
        virtual.seek(offset)
        base["finish"](machine, nodes, virtual)
        virtual.seek(0)
        prefix = virtual.read(cut)
        virtual.seek(HEADER.unpack_from(prefix)[4])
        return struct.pack("<I", cut) + prefix + virtual.read()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--desktop", action="store_true", help="include installed Xfce files and pkg")
    parser.add_argument("site", type=Path)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    if args.output.exists() and args.site.samefile(args.output):
        parser.error("input and output must be distinct")
    with args.site.open("rb") as source, mmap.mmap(source.fileno(), 0, access=mmap.ACCESS_READ) as data:
        result = layout(data, desktop=args.desktop)
    args.output.write_bytes(result)


if __name__ == "__main__":
    main()
