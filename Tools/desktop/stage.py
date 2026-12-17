"""Build a separate, read-only QEMU image for Xfce and Xorg compatibility probes."""
import argparse
import hashlib
from pathlib import Path
import re
import secrets
import runpy
import sys
import tarfile
import tempfile

sys.dont_write_bytecode = True
import repository


PROJECT = Path(__file__).resolve().parents[2]
BUILD = PROJECT / ".build"
BASE = runpy.run_path(str(PROJECT / "Tools" / "pack-base.py"))
MACHINES = {"aarch64": (183, BUILD / "base.txz"), "amd64": (62, BUILD / "x86_64" / "base.txz")}
BINARIES = {
    "xfconf-query", "xfce4-session", "xfce4-panel", "xfwm4",
    "dbus-daemon", "dbus-launch", "dbus-run-session", "dbus-uuidgen",
    "xauth", "xinit", "xkbcomp", "xdpyinfo", "xeyes", "xsetroot", "xev",
}
REQUIRED = {"/usr/local/bin/" + name for name in BINARIES} | {
    "/usr/local/libexec/Xorg",
    "/usr/local/lib/xfce4/xfconf/xfconfd",
    "/usr/local/lib/xorg/modules/drivers/scfb_drv.so",
    "/usr/local/lib/xorg/modules/input/mouse_drv.so",
    "/usr/local/lib/xorg/modules/input/kbd_drv.so",
}
XKB = "/usr/local/share/X11/xkb"
KEYMAPS = "/usr/local/share/xkeyboard-config-2"


DESKTOP_BIN = {
    "iceauth", "dbus-update-activation-environment", "xfdesktop", "xfsettingsd", "xfce4-settings-manager", "xfce4-appearance-settings",
    "xfce4-about", "xfce4-popup-applicationsmenu", "mousepad", "Thunar", "thunar",
    "glib-compile-schemas", "gdk-pixbuf-query-loaders", "dbus-send", "dbus-monitor", "gdbus",
    "xprop", "xwininfo", "fc-list", "fc-match", "gtk3-demo", "gtk-launch",
}


def selected(path, desktop=False):
    if desktop and path.startswith("/usr/local/"):
        name = path[len("/usr/local/"):]
        if name in {"bin/" + program for program in DESKTOP_BIN} or name.startswith((
                "lib/xorg/modules/input/", "lib/xfce4/", "lib/gdk-pixbuf-2.0/",
                "etc/xdg/", "share/xfce4/", "share/xfwm4/", "share/themes/Default/xfwm4/",
                "share/glib-2.0/schemas/", "share/gtksourceview-4/", "share/applications/", "share/desktop-directories/",
                "share/backgrounds/xfce/", "share/fonts/dejavu/", "share/dbus-1/services/",
                "share/icons/hicolor/", "share/icons/Adwaita/")):
            return True
    return (path in REQUIRED or path == XKB or path.startswith(KEYMAPS + "/")
            or path == "/usr/local/share/dbus-1/session.conf"
            or path.startswith("/usr/local/share/X11/xorg.conf.d/")
            or re.fullmatch(r"/usr/local/lib/xorg/modules/[^/]+\.so", path)
            or re.fullmatch(r"/usr/local/lib/[^/]+\.so(?:\.[^/]+)?", path))


def parent_dirs(nodes, path):
    parent = BASE["parent"](path)
    if parent in nodes:
        if not nodes[parent].member.isdir():
            raise ValueError(f"not a guest directory: {parent}")
        return
    if not parent.startswith(b"/usr/local"):
        raise ValueError(f"missing base directory: {parent}")
    parent_dirs(nodes, parent)
    item = tarfile.TarInfo("." + parent.decode("ascii"))
    item.type = tarfile.DIRTYPE
    item.mode = 0o755
    nodes[parent] = BASE["Node"](item)


def append_member(nodes, output, archive, item, machine, desktop=False):
    # Paths are keys in the guest's in-memory index. No archive entry
    # determines a host path or is extracted to the host filesystem.
    if not item.name.startswith("/usr/local/") or not selected(item.name, desktop):
        raise ValueError(f"unexpected guest file: {item.name}")
    item.name = "." + item.name
    path = BASE["absolute"](item.name)
    if path in nodes or item.mode & 0o7000:
        raise ValueError(f"conflicting or privileged guest file: {path}")
    parent_dirs(nodes, path)
    if item.issym():
        target = item.linkname
        if not ((path.decode() == XKB and target == KEYMAPS) or
                (target not in (".", "..") and re.fullmatch(r"[A-Za-z0-9._+-]+", target))):
            raise ValueError(f"unexpected symbolic link: {path} -> {target}")
        payload = target.encode("ascii")
    elif item.isfile() and 0 <= item.size <= 64 * repository.MIB:
        payload = archive.extractfile(item).read()
        if len(payload) != item.size:
            raise ValueError(f"truncated member: {path}")
        if payload.startswith(b"\x7fELF") and (
                payload[4:7] != b"\x02\x01\x01" or int.from_bytes(payload[18:20], "little") != machine):
            raise ValueError(f"wrong ELF architecture: {path}")
        output.write(bytes(-output.tell() % 4096))
    else:
        raise ValueError(f"unexpected archive entry: {path}")
    if output.tell() + len(payload) >= BASE["LIMIT"]:
        raise ValueError("probe payload exceeds the base image size limit")
    nodes[path] = BASE["Node"](item, output.tell(), len(payload))
    output.write(payload)


def image(abi, directory, rows, output, desktop=False):
    machine, release = MACHINES[abi]
    with release.open("rb") as source:
        digest = hashlib.sha256()
        for block in iter(lambda: source.read(repository.MIB), b""):
            digest.update(block)
        if BASE["ARCHIVES"].get(digest.hexdigest()) != machine:
            raise ValueError(f"{release} does not match the pinned 15.2 release")
        source.seek(0)
        output.write(bytes(BASE["HEADER"].size))
        nodes = BASE["payloads"](source, output)
    for name, row in rows.items():
        with (directory / (name + ".pkg")).open("rb") as source:
            repository.verify(source, row)
            with repository.decompress(source, 256 * repository.MIB) as archive:
                for item in archive:
                    if selected(item.name, desktop) and not item.isdir():
                        append_member(nodes, output, archive, item, machine, desktop)
    if desktop:
        files = {
            "/etc/machine-id": (secrets.token_hex(16) + "\n").encode("ascii"),
            "/usr/local/etc/swiftbsd-xfce.sh": Path(__file__).with_name("session.sh").read_bytes(),
        }
        for path, data in files.items():
            key = path.encode("ascii")
            if key in nodes or len(data) > 65536:
                raise ValueError(f"conflicting or excessive desktop configuration: {path}")
            entry = tarfile.TarInfo("." + path)
            entry.mode = 0o444
            entry.size = len(data)
            output.write(bytes(-output.tell() % 4096))
            nodes[key] = BASE["Node"](entry, output.tell(), len(data))
            output.write(data)
    required = REQUIRED.copy()
    if desktop:
        required.update("/usr/local/bin/" + name for name in (
            "xfdesktop", "xfsettingsd", "iceauth", "mousepad", "Thunar", "xfce4-settings-manager",
            "glib-compile-schemas", "gdk-pixbuf-query-loaders", "xprop", "xwininfo"))
    for path in required:
        if path.encode() not in nodes:
            raise ValueError(f"missing probe file: {path}")
    return BASE["finish"](machine, nodes, output)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("arch", choices=repository.ABI)
    parser.add_argument("--offline", action="store_true", help="require all necessary data to be cached")
    parser.add_argument("--image", action="store_true", help="download verified packages and write the guest image")
    parser.add_argument("--catalog-sha256", help="require this exact signed packagesite.yaml digest")
    parser.add_argument("--xfce", action="store_true", help="stage a complete set of Xfce session components")
    args = parser.parse_args()
    abi = repository.ABI[args.arch]
    directory = BUILD / "xfce" / abi
    if directory.resolve() != directory:
        parser.error("the guest staging directory cannot contain symbolic links")
    directory.mkdir(parents=True, exist_ok=True)
    chosen = repository.stage(directory, abi, plan=not args.image, offline=args.offline,
                              expected=args.catalog_sha256, desktop=args.xfce)
    if args.image:
        destination = directory / ("xfce.img" if args.xfce else "probe.img")
        with tempfile.TemporaryDirectory(dir=directory) as work:
            pending = Path(work) / "probe.img"
            with pending.open("wb") as output:
                count, size = image(abi, directory, chosen, output, args.xfce)
            pending.replace(destination)
        print(f"{destination} contains {count} entries, {size} bytes")


if __name__ == "__main__":
    main()
