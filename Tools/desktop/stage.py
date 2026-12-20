"""Build a separate, read-only QEMU image for Xfce and Xorg compatibility probes."""
import argparse
import hashlib
import json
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
    "/usr/local/lib/xorg/modules/drivers/modesetting_drv.so",
    "/usr/local/lib/xorg/modules/input/mouse_drv.so",
    "/usr/local/lib/xorg/modules/input/kbd_drv.so",
}
XKB = "/usr/local/share/X11/xkb"
KEYMAPS = "/usr/local/share/xkeyboard-config-2"


DESKTOP_BIN = {
    "xfdesktop", "xfsettingsd", "xfce4-settings-manager", "xfce4-appearance-settings",
    "xfce4-about", "xfce4-popup-applicationsmenu", "mousepad", "xfce4-terminal", "dillo", "dpid", "dpidc", "Thunar", "thunar",
    "glib-compile-schemas", "gdk-pixbuf-query-loaders", "dbus-send", "dbus-monitor", "gdbus",
    "xprop", "xwininfo", "fc-list", "fc-match", "gtk3-demo", "gtk-launch",
    "iceauth", "xset", "xrandr", "xfce4-appfinder", "xfce4-session-logout", "startxfce4",
    "xfconf-query", "gsettings", "dbus-update-activation-environment",
}


DESKTOP_PATHS = {"bin/" + program for program in DESKTOP_BIN}


def selected(path, desktop=False):
    if path.startswith("/usr/local/lib/libvte-2.91-gtk4.so"):
        return False
    if desktop and path.startswith("/usr/local/"):
        name = path[len("/usr/local/"):]
        if name in DESKTOP_PATHS or name == "libexec/dillo/dpi/file/file.dpi" or name.startswith((
                "lib/xorg/modules/input/", "lib/xfce4/", "lib/gdk-pixbuf-2.0/",
                "etc/xdg/", "share/pixmaps/", "share/xfce4/", "share/xfwm4/", "share/themes/Default/xfwm4/",
                "share/glib-2.0/schemas/", "share/applications/", "share/desktop-directories/",
                "share/backgrounds/xfce/", "share/fonts/dejavu/", "share/dbus-1/services/",
                "share/icons/hicolor/", "share/icons/Adwaita/", "share/mime/packages/",
                "share/X11/locale/", "share/gtksourceview-4/", "share/licenses/")):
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


def desktop_config(nodes, output, autostart=False, *, provenance=None, cron=False):
    if cron and not autostart:
        raise ValueError("cron requires a standalone desktop")
    # Guest-only settings for an ephemeral, single-user workstation.
    # FreeBSD pkg normally populates its MIME database with an install-time
    # trigger. Keep only the essential image formats used by GTK here.
    files = {
        "/etc/machine-id": (secrets.token_hex(16) + "\n").encode("ascii"),
        "/usr/local/etc/swiftbsd-panel.sh": Path(__file__).with_name("panel.sh").read_bytes(),
        "/usr/local/etc/dillo/dpidrc": (
            b"dpi_dir=/usr/local/libexec/dillo/dpi\nproto.file=file/file.dpi\n"),
        "/usr/local/etc/dillo/dillorc": (
            b"start_page=file:///usr/local/share/swiftbsd/index.html\n"
            b"home=file:///usr/local/share/swiftbsd/index.html\n"
            b"geometry=880x610\n"),
        "/usr/local/share/swiftbsd/index.html": (
            b'<!doctype html><html><head><title>SwiftBSD Desktop</title><style>'
            b'body {background:#f1f6fa; color:#152f45; font:16px sans-serif; margin:40px;}'
            b'h1 {color:#ffffff; background:#144763; padding:30px;}'
            b'h2 {color:#156b74;} code {font-weight:bold;}</style></head><body>'
            b'<h1>Welcome to SwiftBSD</h1>'
            b'<p>This desktop runs FreeBSD 15.2 programs on an Embedded Swift kernel.</p>'
            b'<h2>Explore the guest</h2><p>Open Terminal from the panel. Try '
            b'<code>uname -m</code>, <code>ps -ax</code> and <code>df -h</code>.</p>'
            b'<h2>Save a file</h2><p>Use Mousepad to edit text. The quick desktop loses all changes '
            b'at shutdown. In the system profile only <code>/data</code> persists.</p>'
            b'<p><a href="about.html">About this browser</a> &nbsp; '
            b'<a href="https://docs.freebsd.org/en/books/handbook/">FreeBSD Handbook (online)</a></p>'
            b'</body></html>'),
        "/usr/local/share/swiftbsd/about.html": (
            b'<!doctype html><html><head><title>About Dillo</title></head><body>'
            b'<h1>Dillo</h1><p>This local page is part of the SwiftBSD guest. '
            b'The quick profile has no network device. The system profile uses QEMU user networking.</p>'
            b'<p>The guest runs as root. Only open trusted pages.</p>'
            b'<p><a href="index.html">Back to SwiftBSD</a></p></body></html>'),
        "/usr/local/etc/fonts/fonts.conf": (
            b'<fontconfig><dir>/usr/local/share/fonts/dejavu</dir>'
            b'<alias><family>Sans</family><prefer><family>DejaVu Sans</family></prefer></alias>'
            b'<alias><family>sans-serif</family><prefer><family>DejaVu Sans</family></prefer></alias>'
            b'<alias><family>serif</family><prefer><family>DejaVu Serif</family></prefer></alias>'
            b'<alias><family>Monospace</family><prefer><family>DejaVu Sans Mono</family></prefer></alias>'
            b'<cachedir prefix="xdg">fontconfig</cachedir></fontconfig>\n'),
        "/usr/local/share/mime/globs2": (
            b"50:image/png:*.png\n50:image/jpeg:*.jpg\n50:image/jpeg:*.jpeg\n"
            b"50:image/svg+xml:*.svg\n50:image/gif:*.gif\n50:text/plain:*.txt\n50:application/x-desktop:*.desktop\n"),
        "/usr/local/share/mime/magic": (
            b"MIME-Magic\0\n[80:image/png]\n>0=\0\4\x89PNG\n[80:image/jpeg]\n>0=\0\3\xff\xd8\xff\n"
            b"[80:image/gif]\n>0=\0\4GIF8\n[80:image/svg+xml]\n>0=\0\4<svg+200\n"),
    }
    if provenance:
        files["/usr/local/share/swiftbsd/packages.json"] = json.dumps(
            provenance, sort_keys=True, separators=(",", ":")).encode("ascii") + b"\n"
    if autostart:
        files["/usr/local/share/swiftbsd/index.html"] = (
            b'<!doctype html><html><head><title>SwiftBSD Desktop</title><style>'
            b'body {background:#f1f6fa; color:#152f45; font:16px sans-serif; margin:40px;}'
            b'h1 {color:white; background:#144763; padding:26px;}'
            b'h2 {color:#156b74;} code {font-weight:bold;}</style></head><body>'
            b'<h1>Welcome to SwiftBSD</h1>'
            b'<p>FreeBSD 15.2 userland and Xfce on an Embedded Swift kernel.</p>'
            b'<h2>Install a package</h2>'
            b'<p>In Terminal, run <code>pkg install neovim</code> or '
            b'<code>pkg install firefox</code>. The FreeBSD quarterly mirror needs Internet access.</p>'
            b'<h2>Keep your work</h2>'
            b'<p>Files in <code>/data/home</code> and installed packages survive a reboot. To shut down, run '
            b'<code>sync &amp;&amp; /sbin/reboot -pq</code>.</p>'
            b'<p>This preview runs as root. Use trusted code and test data.</p>'
            b'<a href="about.html">About this browser</a> &nbsp; '
            b'<a href="https://docs.freebsd.org/en/books/handbook/">FreeBSD Handbook</a></body></html>')
        from session import XORG_CONFIG
        files["/usr/local/etc/X11/swiftbsd.conf"] = XORG_CONFIG.encode("ascii")
        files["/usr/local/etc/swiftbsd-session.sh"] = Path(__file__).with_name("start-session.sh").read_bytes()
        # Enable stock local logging on the standalone desktop only. Use
        # both -s flags to suppress the network socket entirely.
        files["/etc/rc.conf.local"] = (b'newsyslog_enable="YES"\n'
                                       b'syslogd_enable="YES"\n'
                                       b'syslogd_flags="-ss"\n')
        files["/etc/rc.local"] = (b"/bin/sh /usr/local/etc/swiftbsd-session.sh "
                                  b"</dev/null >/tmp/swiftbsd-session.log 2>&1 &\n")
    if cron:
        # Only user crontabs should run in this profile. Disable stock
        # maintenance and atrun without changing the release archive.
        for root in (b"/etc/cron.d", b"/usr/local/etc/cron.d", b"/var/cron/tabs"):
            if root in nodes and not nodes[root].member.isdir():
                raise ValueError(f"unexpected cron directory: {root}")
            for path in list(nodes):
                if path.startswith(root + b"/"):
                    del nodes[path]
        nodes.pop(b"/etc/crontab", None)
        files["/etc/rc.conf.local"] += b'cron_enable="YES"\n'
    for filename, data in files.items():
        path = filename.encode("ascii")
        if path in nodes or len(data) > 65536:
            raise ValueError(f"conflicting or excessive guest configuration: {filename}")
        parent_dirs(nodes, path)
        entry = tarfile.TarInfo("." + filename)
        entry.mode = 0o444
        entry.size = len(data)
        # BaseImage requires page alignment for every regular file.
        output.write(bytes(-output.tell() % 4096))
        nodes[path] = BASE["Node"](entry, output.tell(), len(data))
        output.write(data)


def image(abi, directory, rows, output, desktop=False, packages=None, autostart=False, *, cron=False):
    machine, release = MACHINES[abi]
    with release.open("rb") as source:
        digest = hashlib.sha256()
        for block in iter(lambda: source.read(repository.MIB), b""):
            digest.update(block)
        if BASE["ARCHIVES"].get(digest.hexdigest()) != machine:
            raise ValueError(f"{release} does not match the pinned 15.2 release")
        source.seek(0)
        output.write(bytes(BASE["HEADER"].size))
        nodes = BASE["payloads"](source, output, swiftbsd_host=desktop)
    for name, row in rows.items():
        with (directory / (name + ".pkg")).open("rb") as source:
            repository.verify(source, row)
            with repository.decompress(source, 256 * repository.MIB) as archive:
                for item in archive:
                    if selected(item.name, desktop) and not item.isdir():
                        append_member(nodes, output, archive, item, machine, desktop)
    if desktop:
        # The same volume supports single-user and multiuser kernels. Site
        # files are additions to the pinned release, never replacements.
        config = BASE["site_files"](PROJECT / "Config", release, directory / "xfce.img")
        if cron:
            config["fstab"] += b"\ntmpfs /var/cron/tabs tmpfs rw,mode=0700 0 0\n"
        BASE["add_site"](nodes, output, config)
        # Record the exact inputs whose bytes were checked above. Do not
        # infer installed packages from the base image or populate pkg's DB.
        provenance = {"abi": abi, "base_sha256": digest.hexdigest(),
                      "packages": [{k: row[k] for k in ("name", "origin", "version", "sum")}
                                   for row in rows.values()]}
        desktop_config(nodes, output, autostart, provenance=provenance, cron=cron)
        for name in ("xfdesktop", "xfsettingsd", "xfce4-appfinder", "Thunar", "thunar",
                     "iceauth", "glib-compile-schemas", "gdk-pixbuf-query-loaders", "dbus-send", "gdbus",
                     "xwininfo", "xprop", "mousepad", "xfce4-terminal", "dillo", "dpid", "dpidc", "xfce4-settings-manager", "fc-match", "gsettings"):
            if ("/usr/local/bin/" + name).encode() not in nodes:
                raise ValueError(f"missing Xfce component: {name}")
        for path in (b"/usr/local/lib/libvte-2.91.so.0", b"/usr/local/libexec/dillo/dpi/file/file.dpi"):
            if path not in nodes:
                raise ValueError(f"missing application component: {path!r}")
    for path in REQUIRED:
        if path.encode() not in nodes:
            raise ValueError(f"missing probe file: {path}")
    if packages is not None:
        pkg = runpy.run_path(str(PROJECT / "Tools/packages.py"))
        metadata = []
        names, fetch = packages
        files = pkg["verified"](abi, [*pkg["DEFAULTS"], *names], fetch, metadata)
        pkg["add_repository"](nodes, output, files, metadata, machine)
    return BASE["finish"](machine, nodes, output)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("arch", choices=repository.ABI)
    parser.add_argument("--offline", action="store_true", help="require all necessary data to be cached")
    parser.add_argument("--image", action="store_true", help="download verified packages and write the guest image")
    parser.add_argument("--catalog-sha256", help="require this exact signed packagesite.yaml digest")
    parser.add_argument("--xfce", action="store_true", help="stage a complete set of Xfce session components")
    parser.add_argument("--packages", action="store_true", help="add a pkg-static repository to Xfce")
    parser.add_argument("--include", action="append", default=[], help="include another verified FreeBSD package")
    parser.add_argument("--autostart", action="store_true", help="launch Xfce from guest rc.local in a separate image")
    parser.add_argument("--cron", action="store_true", help="enable cron with a private volatile user spool")
    args = parser.parse_args()
    if args.cron and not args.autostart:
        parser.error("--cron requires --autostart")
    if args.autostart and not args.packages:
        parser.error("--autostart requires --packages --xfce --image")
    if (args.packages and not (args.xfce and args.image)) or (args.include and not args.packages):
        parser.error("--packages requires --xfce --image, --include requires --packages")
    abi = repository.ABI[args.arch]
    directory = BUILD / "xfce" / abi
    if directory.resolve() != directory:
        parser.error("the guest staging directory cannot contain symbolic links")
    directory.mkdir(parents=True, exist_ok=True)
    chosen = repository.stage(directory, abi, plan=not args.image, offline=args.offline,
                              expected=args.catalog_sha256, desktop=args.xfce)
    if args.image:
        destination = directory / ("xfce-cron.img" if args.cron else
                                   "xfce-boot.img" if args.autostart else "xfce-pkg.img" if args.packages else
                                   "xfce.img" if args.xfce else "probe.img")
        with tempfile.TemporaryDirectory(dir=directory) as work:
            pending = Path(work) / "probe.img"
            with pending.open("wb") as output:
                count, size = image(abi, directory, chosen, output, args.xfce,
                                    (args.include, not args.offline) if args.packages else None,
                                    args.autostart, cron=args.cron)
            pending.replace(destination)
        print(f"{destination} contains {count} entries, {size} bytes")


if __name__ == "__main__":
    main()
