"""Verify a FreeBSD quarterly catalogue and fetch a limited diagnostic subset."""
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
import hashlib
import io
import json
from pathlib import Path
import re
import subprocess
import tarfile
import tempfile


# FreeBSD 15.2 /usr/share/keys/pkg/trusted/pkg.freebsd.org.2013102301.
# Reject other signing keys, including ones supplied by the repository.
TRUSTED = "b0170035af3acc5f3f3ae1859dc717101b4e6c1d0a794ad554928ca0cbb2f438"
ABI = {"arm64": "aarch64", "x86_64": "amd64"}
MIB = 1 << 20
ROOTS = ("xfce4-conf", "xfce4-session", "xfce4-panel", "xfce4-wm",
         "xf86-video-scfb", "xorg-server", "xinit", "xauth", "xkbcomp",
         "xkeyboard-config", "dbus", "xdpyinfo", "xeyes", "xsetroot",
         "xf86-input-keyboard", "xf86-input-mouse", "xev")


DESKTOP = ROOTS + (
    "xfce4-desktop", "xfce4-settings", "xfce4-appfinder", "iceauth", "xset", "xrandr",
    "gdk-pixbuf-extra", "librsvg2-rust", "adwaita-icon-theme-legacy", "shared-mime-info",
    "xprop", "xwininfo", "dejavu", "gsettings-desktop-schemas",
    "hicolor-icon-theme", "adwaita-icon-theme", "mousepad", "thunar", "xfce4-terminal", "dillo",
)


def decompress(source, limit):
    """Bound both zstd's decoding window and the uncompressed tar size."""
    source.seek(0)
    with subprocess.Popen(["zstd", "--quiet", "--decompress", "--stdout", "--memory=128MB"],
                          stdin=source, stdout=subprocess.PIPE) as proc:
        data = proc.stdout.read(limit + 1)
        if len(data) > limit:
            proc.kill()
            raise ValueError("package expands beyond the staging limit")
        if proc.wait() != 0:
            raise ValueError("invalid compressed package")
    return tarfile.open(fileobj=io.BytesIO(data), mode="r:")


def signed_index(source, directory):
    fields = {}
    sizes = {"packagesite.yaml": 128 * MIB, "packagesite.yaml.pub": 4096,
             "packagesite.yaml.sig": 4096}
    with decompress(source, 129 * MIB) as tar:
        for item in tar:
            if (not item.isfile() or item.name in fields or
                    not 0 < item.size <= sizes.get(item.name, 0)):
                raise ValueError("unexpected catalogue archive member")
            fields[item.name] = tar.extractfile(item).read()
    if fields.keys() != sizes.keys():
        raise ValueError("incomplete catalogue signature")
    payload = fields["packagesite.yaml"]
    digest = authenticate(payload, fields["packagesite.yaml.pub"], fields["packagesite.yaml.sig"], directory)
    return payload, digest


def authenticate(payload, key, signature, directory):
    if hashlib.sha256(key).hexdigest() != TRUSTED:
        raise ValueError("catalogue signed by an unknown key")
    # usr.sbin/pkg/rsa.c verifies the hex SHA-256 string with no trailing LF.
    digest = hashlib.sha256(payload).hexdigest()
    with tempfile.TemporaryDirectory(dir=directory) as work:
        pem = Path(work) / "repo.pem"
        sig = Path(work) / "repo.sig"
        pem.write_bytes(key)
        sig.write_bytes(signature)
        subprocess.run(["openssl", "dgst", "-sha256", "-verify", pem, "-signature", sig],
                       input=digest.encode("ascii"), check=True, capture_output=True)
    return digest


def packages(payload, abi):
    rows = {}
    duplicates = set()
    for record in io.BytesIO(payload):
        row = json.loads(record)
        if row.get("abi") not in (f"FreeBSD:15:{abi}", "FreeBSD:15:*"):
            continue
        name = row["name"]
        if name in rows:
            duplicates.add(name)
        rows[name] = row
    # No dependency solver here. Fail if a required name is ambiguous.
    for name in duplicates:
        del rows[name]
    return rows


def closure(rows, roots, libraries_only):
    chosen = {}
    todo = list(roots)
    while todo:
        name = todo.pop()
        if name in chosen:
            continue
        if name not in rows:
            raise ValueError(f"package missing or ambiguous: {name}")
        row = chosen[name] = rows[name]
        needs = set(row.get("shlibs_required", []))
        if libraries_only and name == "vte3":
            # FreeBSD packages both VTE ABIs. Xfce Terminal needs only the
            # GTK3 library. Its GTK4 sibling alone needs these two libraries.
            needs -= {"libgtk-4.so.1", "libgraphene-1.0.so.0"}
        for dep in row.get("deps", {}):
            if dep not in rows:
                raise ValueError(f"{name}: missing or ambiguous dependency {dep}")
            if not libraries_only or needs.intersection(rows[dep].get("shlibs_provided", [])):
                todo.append(dep)
    return dict(sorted(chosen.items()))


def checksum(source):
    # pkg's legacy BLAKE2_BASE32 (2$): 512-bit BLAKE2b, low bits first.
    digest = hashlib.blake2b()
    for block in iter(lambda: source.read(MIB), b""):
        digest.update(block)
    value = int.from_bytes(digest.digest(), "little")
    alphabet = "ybndrfg8ejkmcpqxot1uwisza345h769"
    return "2$" + "".join(alphabet[(value >> shift) & 31] for shift in range(0, 512, 5))


def check_row(name, row, *, max_bytes=48 * MIB):
    if not re.fullmatch(r"[A-Za-z0-9_+-][A-Za-z0-9_+.-]*", name) or row["name"] != name:
        raise ValueError("unexpected package name")
    if (not re.fullmatch(r"All/Hashed/[A-Za-z0-9_+.,~-]+\$[a-z1-9]{8}\.pkg", row["path"])
            or not re.fullmatch(r"2\$[a-z1-9]{103}", row["sum"])
            or not 0 < row["pkgsize"] <= max_bytes or row["prefix"] != "/usr/local"):
        raise ValueError(f"{name}: unsupported package format, size or prefix")


@contextmanager
def cached(path, url, limit, offline, *, timeout=90):
    """Only publish downloaded data after the caller verifies it."""
    if path.exists() or offline:
        if path.is_symlink() or not path.is_file() or path.stat().st_size > limit:
            raise ValueError(f"missing or invalid cached file: {path}")
        with path.open("rb") as existing:
            yield existing
        return
    with tempfile.TemporaryDirectory(dir=path.parent) as work:
        pending = Path(work) / "download"
        subprocess.run(["curl", "--disable", "--fail", "--silent", "--show-error",
                        "--proto", "=https", "--max-time", str(timeout), "--max-filesize", str(limit),
                        "--output", pending, url], check=True)
        if pending.stat().st_size > limit:
            raise ValueError("download exceeded size limit")
        with pending.open("rb") as source:
            yield source
        pending.replace(path)


def verify(source, row):
    if source.seek(0, 2) != row["pkgsize"]:
        raise ValueError(f"{row['name']}: package size mismatch")
    source.seek(0)
    if checksum(source) != row["sum"]:
        raise ValueError(f"{row['name']}: package digest mismatch")


def stage(directory, abi, plan=False, offline=False, expected=None, desktop=False):
    base = f"https://pkg.FreeBSD.org/FreeBSD:15:{abi}/quarterly/"
    with cached(directory / "packagesite.pkg", base + "packagesite.pkg", 32 * MIB, offline) as archive:
        payload, digest = signed_index(archive, directory)
        if expected is not None and expected != digest:
            raise ValueError(f"catalogue differs from the expected digest, received {digest}")
    rows = packages(payload, abi)
    if "xfce" not in rows:
        raise ValueError(f"no Xfce catalogue for {abi}")
    full = closure(rows, ["xfce", "xorg-server", "xf86-video-scfb", "xinit"], False)
    chosen = closure(rows, DESKTOP if desktop else ROOTS, True)
    print(f"{abi} signed index SHA256 {digest}")
    for title, subset in (("Full dependency graph", full), ("Xfce" if desktop else "Probe", chosen)):
        size = sum(p["pkgsize"] for p in subset.values())
        disk = sum(p["flatsize"] for p in subset.values())
        print(f"{title}: {len(subset)} packages, {size / MIB:.1f} MiB compressed, "
              f"{disk / MIB:.1f} MiB unpacked")
    for name, row in chosen.items():
        check_row(name, row)
    if sum(row["pkgsize"] for row in chosen.values()) > 180 * MIB:
        raise ValueError("probe selection exceeds the 180 MiB per-architecture download limit")
    lock = {"abi": abi, "packagesite_sha256": digest,
            "packages": [{k: row[k] for k in ("name", "version", "path", "sum", "pkgsize")}
                         for row in chosen.values()]}
    path = directory / ("desktop-apps-selection.json" if desktop else "selection.json")
    if path.is_symlink() or (path.exists() and lock != json.loads(path.read_text())):
        raise ValueError("catalogue changed relative to the cached selection, use a fresh workspace")
    if not path.exists():
        with path.open("x") as output:
            json.dump(lock, output, indent=2, sort_keys=True)
            output.write("\n")
    if plan:
        return chosen

    def download(row):
        with cached(directory / (row["name"] + ".pkg"), base + row["path"], row["pkgsize"], offline) as package:
            verify(package, row)

    with ThreadPoolExecutor(max_workers=4) as pool:
        list(pool.map(download, chosen.values()))
    return chosen
