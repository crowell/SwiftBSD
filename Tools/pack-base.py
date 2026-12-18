"""Build an indexed, read-only SwiftBSD base image from a pinned FreeBSD release."""
import argparse
from dataclasses import dataclass, field
import hashlib
from pathlib import Path
import shutil
import stat
import struct
import tarfile
import tempfile


# FreeBSD 15.2-RELEASE MANIFEST SHA256 -> ELF e_machine.
ARCHIVES = {
    "3728bedd87e5eb2d5c8c9c050603d4b1c1ba2407412f65c2a3334415f0a022c5": 183,
    "832a89c513861f73a8e5c13ef36be481dc06e4d3375c82c306ec76c239437a17": 62,
}
LIMIT = 1 << 30
SITE_FILES = ("rc.conf", "fstab", "resolv.conf")
SITE_LIMIT = 64 * 1024
HEADER = struct.Struct("<4sIIIII")
ENTRY = struct.Struct("<8I2H3I")


@dataclass
class Node:
    member: tarfile.TarInfo
    start: int = 0
    size: int = 0
    links: int = 1
    children: list = field(default_factory=list)


def absolute(name):
    if name == ".":
        return b"/"
    value = name.encode("utf-8", "surrogateescape")
    if not value.startswith(b"./") or len(value) > 1024 or b"\0" in value:
        raise ValueError(f"invalid archive name {name!r}")
    for component in value[2:].split(b"/"):
        if component in (b"", b".", b"..") or len(component) > 255:
            raise ValueError(f"invalid path component {name!r}")
    return value[1:]


def parent(path):
    return path.rpartition(b"/")[0] or b"/"


def payloads(source, output, *, swiftbsd_host=False):
    # No host paths are derived from archive entries. Regular files stream
    # straight into the image on page boundaries, with no unpacked tree.
    nodes = {}
    with tarfile.open(fileobj=source, mode="r|xz", bufsize=1 << 20) as archive:
        for member in archive:
            path = absolute(member.name)
            if path in nodes:
                raise ValueError(f"duplicate name {path!r}")
            node = nodes[path] = Node(member)
            if member.isfile():
                output.write(bytes(-output.tell() % 4096))
                node.start, node.size = output.tell(), member.size
                if node.start + node.size >= LIMIT:
                    raise ValueError("file data exceeds the image limit")
                with archive.extractfile(member) as data:
                    shutil.copyfileobj(data, output, length=1 << 20)
                if output.tell() != node.start + node.size:
                    raise ValueError(f"short payload {path!r}")
                if swiftbsd_host and path == b"/etc/hosts":
                    # The desktop kernel reports this hostname. Preserve
                    # the release entries and allow offline getaddrinfo(3)
                    # to resolve the local machine without querying DNS.
                    alias = b"\n127.0.0.1\t\tswiftbsd\n"
                    if output.tell() + len(alias) >= LIMIT:
                        raise ValueError("site data exceeds the image limit")
                    output.write(alias)
                    node.size += len(alias)
            elif member.issym():
                target = member.linkname.encode("utf-8", "surrogateescape")
                if not 0 < len(target) < 1024 or b"\0" in target:
                    raise ValueError(f"invalid symbolic link {path!r}")
                node.start, node.size = output.tell(), len(target)
                output.write(target)
            elif not (member.isdir() or member.islnk()):
                raise ValueError(f"unsupported archive member {path!r}")
    return nodes


def site_files(directory, archive, output):
    if {p.name for p in directory.iterdir()} != set(SITE_FILES):
        raise ValueError("site directory must contain exactly " + ", ".join(SITE_FILES))
    files = {}
    for name in SITE_FILES:
        path = directory / name
        if not stat.S_ISREG(path.lstat().st_mode):
            raise ValueError(f"site file must be a regular file: {path}")
        if path.samefile(archive) or (output.exists() and path.samefile(output)):
            raise ValueError(f"site file aliases archive or output: {path}")
        with path.open("rb") as source:
            data = source.read(SITE_LIMIT + 1)
        if len(data) > SITE_LIMIT:
            raise ValueError(f"site file exceeds {SITE_LIMIT} bytes: {path}")
        files[name] = data
    return files


def add_site(nodes, output, files):
    # Fixed guest paths and metadata. Never replace an archive entry,
    # including a symlink or a hard link, with local configuration.
    for name in (*SITE_FILES, "motd"):
        member = tarfile.TarInfo(f"./etc/{name}")
        path = absolute(member.name)
        if path in nodes:
            raise ValueError(f"site file would replace distribution entry {path!r}")
        member.uid = member.gid = member.mtime = 0
        if name == "motd":
            # rc.d/motd normally creates this link. Install it before
            # mounting /etc read-only, leaving the actual file to rc.
            member.type = tarfile.SYMTYPE
            member.mode = 0o777
            member.linkname = "/var/run/motd"
            data = member.linkname.encode("ascii")
        else:
            data = files[name]
            member.mode = 0o644
            output.write(bytes(-output.tell() % 4096))
        member.size = len(data)
        if output.tell() + member.size >= LIMIT:
            raise ValueError("site data exceeds the image limit")
        nodes[path] = Node(member, output.tell(), member.size)
        output.write(data)


def index_nodes(nodes):
    # Resolve hard links after reading the complete archive. Sharing a Node
    # shares the canonical inode, metadata and bytes, but each path stays unique.
    if b"/" not in nodes or not nodes[b"/"].member.isdir():
        raise ValueError("archive has no root directory")
    for path, node in nodes.items():
        if node.member.islnk():
            seen = set()
            while node.member.islnk():
                target = absolute(node.member.linkname)
                if target in seen or target not in nodes:
                    raise ValueError(f"invalid hard link {path!r}")
                seen.add(target)
                node = nodes[target]
            if not node.member.isfile():
                raise ValueError(f"hard link is not a regular file {path!r}")
            node.links += 1
            nodes[path] = node
        if path != b"/":
            directory = nodes.get(parent(path))
            if directory is None or not directory.member.isdir():
                raise ValueError(f"missing parent of {path!r}")
            directory.children.append(path)

    # Breadth-first order makes each directory's sorted children contiguous.
    order = [b"/"]
    for path in order:
        directory = nodes[path]
        if not directory.member.isdir():
            continue
        directory.start = len(order)
        directory.links = 2
        directory.size = 64  # dot and dotdot in the guest's dirent format
        for child in sorted(directory.children):
            directory.links += int(nodes[child].member.isdir())
            directory.size += (24 + len(child.rpartition(b"/")[2]) + 8) & ~7
            order.append(child)
    if len(order) != len(nodes):
        raise ValueError("disconnected filesystem")
    return {path: i for i, path in enumerate(order)}


def pack(source, output, site=None):
    digest = hashlib.sha256()
    for block in iter(lambda: source.read(1 << 20), b""):
        digest.update(block)
    machine = ARCHIVES.get(digest.hexdigest())
    if machine is None:
        raise ValueError("base.txz does not match a pinned FreeBSD 15.2 release")
    source.seek(0)
    output.write(bytes(HEADER.size))
    nodes = payloads(source, output)
    if site is not None:
        add_site(nodes, output, site)
    return finish(machine, nodes, output)


def finish(machine, nodes, output):
    indices = index_nodes(nodes)
    output.write(bytes(-output.tell() % 8))
    table = output.tell()
    strings = table + len(nodes) * ENTRY.size
    size = strings + sum(map(len, nodes))
    if size >= LIMIT:
        raise ValueError("base image must be smaller than one GiB")
    address = strings
    for path in indices:
        node = nodes[path]
        member = node.member
        kind = stat.S_IFDIR if member.isdir() else stat.S_IFLNK if member.issym() else stat.S_IFREG
        inode = 1024 + indices[absolute(member.name)]
        name = path.rpartition(b"/")[2]
        output.write(ENTRY.pack(indices[parent(path)], inode, kind | (member.mode & 0o7777),
                                member.uid, member.gid, node.links, int(member.mtime),
                                address, len(path), len(name), node.start, len(node.children), node.size))
        address += len(path)
    for path in indices:
        output.write(path)
    if output.tell() != size:
        raise ValueError("inconsistent image length")
    output.seek(0)
    output.write(HEADER.pack(b"SBF1", machine, size, len(nodes), table, strings))
    return len(nodes), size


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("archive", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("--site", type=Path, metavar="DIR",
                        help="add rc.conf, fstab and resolv.conf from DIR and the motd symlink under /etc")
    args = parser.parse_args()
    if args.archive.resolve() == args.output.resolve() or (
            args.output.exists() and args.archive.samefile(args.output)):
        parser.error("input and output must be distinct")
    site = site_files(args.site, args.archive, args.output) if args.site is not None else None
    with args.archive.open("rb") as source:
        with tempfile.NamedTemporaryFile(dir=args.output.parent, delete=False) as output:
            temp = Path(output.name)
            try:
                count, size = pack(source, output, site)
                output.flush()
                temp.replace(args.output)
            finally:
                temp.unlink(missing_ok=True)
    print(f"{args.output} contains {count} entries, {size} bytes")


if __name__ == "__main__":
    main()
