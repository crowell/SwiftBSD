"""Add the Xfce-specific regular files to the bsdinstall distribution set.

Use the same, locally staged and verified Xfce image as the EFI manifest.
Base files come from base.txz. The boot manifest already holds link metadata.
Nothing from the package archive is extracted to host paths.
"""
import io
import mmap
from pathlib import Path
import runpy
import stat
import tarfile

ROOT = Path(__file__).resolve().parents[2]
NATIVE = runpy.run_path(str(ROOT / "Arch/uefi/native-login.py"))
MACHINES = {"arm64": ("aarch64", 183), "amd64": ("amd64", 62)}
SITE_FILES = {b"/etc/machine-id", b"/etc/rc.conf.local", b"/etc/rc.local"}
REQUIRED = SITE_FILES | {
    b"/packages/pkg-static", b"/packages/online.conf", b"/usr/local/libexec/Xorg",
    b"/usr/local/bin/xfce4-session", b"/usr/local/bin/xfce4-terminal",
    b"/usr/local/bin/dillo", b"/usr/local/etc/swiftbsd-session.sh",
}


def installed_path(path):
    if not path.startswith(b"/usr/local/"):
        return path
    # The boot reader needs a spare byte in its PATH_MAX buffer.
    target = b"/boot/swiftbsd-local/" + path[len(b"/usr/local/"):]
    if len(target) >= 1024:
        raise ValueError("desktop path exceeds EFI boot reader capacity")
    return target


def collect(image, machine):
    actual, table, records = NATIVE["entries"](image)
    if actual != machine:
        raise ValueError("Xfce architecture does not match this installer")
    selected = {}
    for path, row in records:
        if not path.startswith((b"/usr/local/", b"/packages/")) and path not in SITE_FILES:
            continue
        mode, start, length = row[2], row[10], row[12]
        if not stat.S_ISREG(mode):
            continue
        name = "." + path.decode("utf-8", "surrogateescape")
        if NATIVE["base"]["absolute"](name) != path or path in selected or mode & 0o6000:
            raise ValueError(f"invalid desktop archive entry {path!r}")
        if start % 4096 or not NATIVE["HEADER"].size <= start <= start + length <= table:
            raise ValueError(f"invalid desktop payload range {path!r}")
        selected[path] = row
    if not REQUIRED.issubset(selected):
        raise ValueError("expected the autostart Xfce package profile")
    if sum(row[12] for row in selected.values()) > 384 << 20:
        raise ValueError("desktop distribution exceeds the installer memory disk")
    return selected


def add_desktop(archive, arch):
    abi, machine = MACHINES[arch]
    path = ROOT / ".build/xfce" / abi / "xfce-boot.img"
    if not path.is_file():
        raise ValueError(f"Build desktop-{arch} before installing the desktop")
    with path.open("rb") as stream, mmap.mmap(stream.fileno(), 0, access=mmap.ACCESS_READ) as image:
        files = collect(image, machine)
        for path, row in files.items():
            # Keep EFI's fixed-size copies separate from mutable packages.
            # The kernel merges the boot tree into /usr/local at runtime.
            target = installed_path(path)
            entry = tarfile.TarInfo(target[1:].decode("utf-8", "surrogateescape"))
            entry.mode = row[2] & 0o777
            entry.uid, entry.gid, entry.mtime = row[3], row[4], row[6]
            entry.size = row[12]
            offset = row[10]
            archive.addfile(entry, io.BytesIO(image[offset:offset + entry.size]))
    return len(files)
