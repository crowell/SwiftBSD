"""Build a read-only subset of FreeBSD 15.2 base.txz without executing any guest code."""
import argparse
import hashlib
from pathlib import Path
import struct
import tarfile

# SHA256 from the FreeBSD release MANIFEST, and corresponding ELF e_machine.
ARCHIVES = {
    "3728bedd87e5eb2d5c8c9c050603d4b1c1ba2407412f65c2a3334415f0a022c5": 183,
    "832a89c513861f73a8e5c13ef36be481dc06e4d3375c82c306ec76c239437a17": 62,
}
PROGRAMS = {
    "/bin/sh", "/bin/echo", "/bin/cat", "/bin/ls", "/bin/pwd", "/bin/sleep",
    "/bin/date", "/usr/bin/true", "/usr/bin/false", "/usr/bin/printf",
    "/bin/chmod", "/bin/cp", "/bin/df", "/bin/expr", "/bin/hostname",
    "/bin/mkdir", "/bin/mv", "/bin/ps", "/bin/rm", "/bin/rmdir", "/bin/sync",
    "/usr/bin/env", "/usr/bin/head", "/usr/bin/sed", "/usr/bin/sort",
    "/usr/bin/tail", "/usr/bin/tr", "/usr/bin/wc", "/usr/bin/which",
    "/sbin/reboot", "/sbin/halt", "/usr/bin/id", "/usr/bin/whoami",
    "/usr/bin/caesar", "/usr/bin/grep", "/usr/bin/uname", "/sbin/init", "/libexec/ld-elf.so.1",
}
DATA = {
    "/bin/freebsd-version", "/usr/bin/rot13",
    "/etc/pwd.db", "/etc/nsswitch.conf", "/etc/group", "/etc/passwd", "/etc/ttys", "/etc/shells", "/etc/login.conf",
    "/usr/share/misc/termcap", "/usr/share/misc/termcap.db",
}
LIMIT = 20 << 20
HEADER = struct.Struct("<4sIII")
ENTRY = struct.Struct("<III96s")


def dependencies(data, machine):
    """Map DT_STRTAB's virtual address through PT_LOAD for both ET_EXEC and PIE."""
    if data[:6] != b"\x7fELF\x02\x01" or struct.unpack_from("<H", data, 18)[0] != machine:
        raise ValueError("wrong ELF class, byte order or architecture")
    phoff = struct.unpack_from("<Q", data, 32)[0]
    stride, count = struct.unpack_from("<HH", data, 54)
    loads, needed = [], []
    strings = length = None
    for i in range(count):
        kind, _, offset, va, _, filesz = struct.unpack_from("<IIQQQQ", data, phoff + i * stride)
        if kind == 1:  # PT_LOAD
            loads.append((va, offset, filesz))
        elif kind == 3 and data[offset:offset + filesz] != b"/libexec/ld-elf.so.1\0":
            raise ValueError("unsupported ELF interpreter")
        elif kind == 2:  # PT_DYNAMIC
            for tag, value in struct.iter_unpack("<QQ", data[offset:offset + filesz]):
                if tag == 0:
                    break
                if tag == 1:  # DT_NEEDED
                    needed.append(value)
                elif tag == 5:
                    strings = value
                elif tag == 10:
                    length = value
    if not needed:
        return
    for va, offset, size in loads:
        if va <= strings and strings + length <= va + size:
            start = offset + strings - va
            for index in needed:
                end = data.index(0, start + index, start + length)
                yield data[start + index:end].decode("ascii")
            return
    raise ValueError("ELF string table is outside file-backed segments")


def collect(source):
    digest = hashlib.sha256()
    with source.open("rb") as archive:
        for block in iter(lambda: archive.read(1 << 20), b""):
            digest.update(block)
        machine = ARCHIVES.get(digest.hexdigest())
        if not machine:
            raise ValueError("base.txz does not match a pinned FreeBSD 15.2 release")
        archive.seek(0)
        candidates = {}
        links = {}
        with tarfile.open(fileobj=archive, mode="r|xz", bufsize=1 << 20) as stream:
            for member in stream:
                path = member.name.removeprefix(".")
                parent, _, name = path.rpartition("/")
                library = parent in ("/lib", "/usr/lib") and ".so." in name
                if member.islnk():
                    links[path] = member.linkname.removeprefix(".")
                if member.isfile() and (path in PROGRAMS or path in DATA or library
                                        or parent in ("/sbin", "/usr/bin", "/bin")) and member.size <= LIMIT:
                    candidates[path] = stream.extractfile(member).read()
    for path, target in links.items():
        if path in PROGRAMS and target in candidates:
            candidates[path] = candidates[target]

    pending = set(PROGRAMS)
    result = {path: candidates[path] for path in DATA}
    result["/etc/termcap"] = result["/usr/share/misc/termcap"]
    while pending:
        path = pending.pop()
        if path in result:
            continue
        if path not in candidates:
            raise ValueError(f"missing FreeBSD file {path}")
        result[path] = candidates[path]
        for library in dependencies(result[path], machine):
            for parent in ("/lib/", "/usr/lib/"):
                if parent + library in candidates:
                    pending.add(parent + library)
                    break
            else:
                raise ValueError(f"missing dependency {library} of {path}")
    return machine, result


def pack(machine, files):
    if not 0 < len(files) <= 128:
        raise ValueError("invalid file count")
    image = bytearray(HEADER.size + ENTRY.size * len(files))
    for index, (path, data) in enumerate(sorted(files.items())):
        name = path.encode("ascii")
        offset = (len(image) + 4095) & ~4095
        if len(name) > 96 or offset + len(data) > LIMIT:
            raise ValueError(f"world image limit exceeded at {path}")
        ENTRY.pack_into(image, HEADER.size + index * ENTRY.size, len(name), offset, len(data), name)
        image.extend(bytes(offset - len(image)))
        image.extend(data)
    HEADER.pack_into(image, 0, b"SBD1", machine, len(files), len(image))
    return image


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("archive", type=Path)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    arch, selected = collect(args.archive)
    data = pack(arch, selected)
    temp = args.output.with_suffix(".part")
    temp.write_bytes(data)
    temp.replace(args.output)
    print(f"{args.output} contains {len(selected)} files, {len(data)} bytes")
