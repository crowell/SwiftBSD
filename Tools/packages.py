"""Build a FreeBSD system image with pkg-static and verified offline packages."""
import argparse
import hashlib
import io
from pathlib import Path
import runpy
import subprocess
import sys
import tarfile
import tempfile
import time
import zipfile

ROOT = Path(__file__).resolve().parents[1]
BUILD = ROOT / ".build"
sys.path.insert(0, str(ROOT / "Tools/desktop"))
import repository
import quarterly

BASE = runpy.run_path(str(ROOT / "Tools/pack-base.py"))
DEFAULTS = ("pkg", "tree", "sl", "unzip", "jq")


def cache(abi):
    if abi not in repository.ABI.values():
        raise ValueError("unsupported package ABI")
    directory = BUILD / "pkg" / abi
    if directory.resolve() != directory:
        raise ValueError("package cache directory cannot be a symbolic link")
    directory.mkdir(parents=True, exist_ok=True)
    return directory


def verified(abi, names, fetch=False, catalogue_rows=None):
    """Check the repository signature, ABI and digest before using any package."""
    directory = cache(abi)
    base = f"https://pkg.FreeBSD.org/FreeBSD:15:{abi}/quarterly/"
    catalogue = directory / "packagesite.pkg"
    desktop = BUILD / "xfce" / abi / "packagesite.pkg"
    if not catalogue.exists() and desktop.is_file() and desktop.resolve() == desktop:
        catalogue = desktop
    with repository.cached(catalogue, base + "packagesite.pkg", 32 << 20, not fetch) as archive:
        data, digest = repository.signed_index(archive, directory)
    rows = repository.packages(data, abi)
    print(f"{abi} signed quarterly catalogue {digest}", flush=True)
    files = {}
    selected = repository.closure(rows, names, False)
    if sum(row["pkgsize"] for row in selected.values()) > 64 << 20:
        raise ValueError("selected package archives exceed the 64 MiB image budget")
    for name in selected:
        if name not in rows:
            raise ValueError(f"package missing or ambiguous for {abi}: {name}")
        row = rows[name]
        repository.check_row(name, row)
        path = directory / (name + ".pkg")
        with repository.cached(path, base + row["path"], row["pkgsize"], not fetch) as package:
            repository.verify(package, row)
        files[name] = path
        if catalogue_rows is not None and name != "pkg":
            catalogue_rows.append(dict(row, path=path.name, repopath=path.name))
    return files


def probe(abi, clang, source, directory):
    cpu = "aarch64" if abi == "aarch64" else "x86_64"
    sysroot = directory / "sysroot"
    sysroot.mkdir()
    source.seek(0)
    subprocess.run(["tar", "-xJf", "-", "-C", sysroot, "./usr/include", "./usr/lib",
                    "./lib", "./libexec"], stdin=source, check=True)
    destination = directory / "pkgmap"
    subprocess.run([clang, f"--target={cpu}-unknown-freebsd15.2", f"--sysroot={sysroot}",
                    "-fuse-ld=lld", "-fPIE", "-pie", "-Wall", "-Werror",
                    ROOT / "Tests/pkgmap.c", "-o", destination], check=True)
    return destination.read_bytes()


def desktop_client(put):
    put("/usr/local/sbin", mode=0o755, kind=tarfile.DIRTYPE)
    for path in ("/usr/local/sbin/pkg-static", "/usr/local/sbin/pkg", "/usr/local/bin/pkg"):
        put(path, b"/packages/pkg-static", 0o777, tarfile.SYMTYPE)
    # A fresh serial login has no launcher environment. Make the signed
    # quarterly source the default even for commands outside Xfce.
    put("/usr/local/etc/pkg.conf", b"/packages/online.conf", 0o777, tarfile.SYMTYPE)
    # Let the installed FreeBSD client select mirrors and authenticate
    # quarterly with the release's own configuration and trusted keys.
    # It sizes downloads against free space on the temporary filesystem.
    put("/packages/ports", mode=0o755, kind=tarfile.DIRTYPE)
    put("/packages/ports/FreeBSD.conf", b'FreeBSD-ports-kmods: { enabled: no }\n')
    put("/packages/online.conf",
        b'PKG_DBDIR: "/data/pkgdb"\nPKG_CACHEDIR: "/data/cache"\n'
        b'REPOS_DIR: ["/etc/pkg", "/packages/ports"]\n'
        # Building a reverse index of every file in ports can take
        # minutes under TCG. Normal install and search use the main index.
        b'PKG_RWHICH_DATABASE: no\n'
        b'PKG_ENV: { TMPDIR: "/data/cache" }\nIP_VERSION: 4\n')


def add_repository(nodes, output, files, rows, machine, test=None):
    # pkg compares even the first file:// fetch against epoch zero.
    created = int(time.time())

    def put(path, data=b"", mode=0o644, kind=tarfile.REGTYPE):
        item = tarfile.TarInfo("." + path)
        item.mtime = created
        key = BASE["absolute"](item.name)
        if key in nodes:
            raise ValueError(f"package setup would replace {path}")
        item.type, item.mode, item.size = kind, mode, len(data)
        if kind == tarfile.SYMTYPE:
            item.linkname = data.decode("ascii")
        output.write(bytes(-output.tell() % 4096))
        if output.tell() + len(data) >= BASE["LIMIT"]:
            raise ValueError("package volume exceeds image limit")
        nodes[key] = BASE["Node"](item, output.tell(), len(data))
        output.write(data)

    # The distribution contains an empty /usr/local directory.
    local = nodes.get(b"/usr/local") if test is not None else None
    if local:
        if not local.member.isdir() or any(k.startswith(b"/usr/local/") for k in nodes):
            raise ValueError("unexpected base contents under /usr/local")
        del nodes[b"/usr/local"]
    if test is not None:
        put("/usr/local", b"/data/local", 0o777, tarfile.SYMTYPE)
    else:
        desktop_client(put)
    for path in ("/packages", "/packages/repos"):
        put(path, mode=0o755, kind=tarfile.DIRTYPE)
    if test is not None:
        put("/packages/pkgmap", test, 0o755)
    for name, path in files.items():
        if name != "pkg":
            put("/packages/" + name + ".pkg", path.read_bytes())
    with files["pkg"].open("rb") as source, repository.decompress(source, 80 << 20) as package:
        item = package.getmember("/usr/local/sbin/pkg-static")
        if not item.isfile() or not 0 < item.size <= 32 << 20:
            raise ValueError("unexpected pkg-static archive member")
        binary = package.extractfile(item).read()
        if (len(binary) != item.size or not binary.startswith(b"\x7fELF\x02\x01\x01")
                or int.from_bytes(binary[18:20], "little") != machine):
            raise ValueError("wrong pkg-static executable")
        put("/packages/pkg-static", binary, 0o755)
    put("/packages/pkg.conf",
        b'PKG_DBDIR: "/data/pkgdb"\nPKG_CACHEDIR: "/data/cache"\n'
        b'REPOS_DIR: ["/packages/repos"]\n')
    put("/packages/repos/Local.conf", b'Local: { url: "file:///packages", enabled: true }\n')
    # Publish only authenticated rows. The guest reads the small
    # subset from the immutable image via pkg's normal file backend.
    for name, data in quarterly.metadata(rows).items():
        put("/packages/" + name, data)
    sample = io.BytesIO()
    with zipfile.ZipFile(sample, "w") as fixture:
        fixture.writestr(zipfile.ZipInfo("sample.txt"), b"swiftbsd", zipfile.ZIP_DEFLATED)
    put("/packages/sample.zip", sample.getvalue())


def image(abi, names, fetch, clang):
    directory = cache(abi)
    rows = []
    files = verified(abi, names, fetch, rows)
    machine = 183 if abi == "aarch64" else 62
    archive = (BUILD if machine == 183 else BUILD / "x86_64") / "base.txz"
    target = directory / "root.img"
    if target.is_symlink():
        raise ValueError("refusing an image symlink")
    with tempfile.TemporaryDirectory(dir=directory) as temp:
        pending = Path(temp) / "root.img"
        with archive.open("rb") as source, pending.open("wb") as output:
            digest = hashlib.sha256()
            for block in iter(lambda: source.read(1 << 20), b""):
                digest.update(block)
            if BASE["ARCHIVES"].get(digest.hexdigest()) != machine:
                raise ValueError("expected a matching FreeBSD 15.2 base.txz")
            source.seek(0)
            output.write(bytes(BASE["HEADER"].size))
            nodes = BASE["payloads"](source, output)
            BASE["add_site"](nodes, output, BASE["site_files"](ROOT / "Config", archive, target))

            add_repository(nodes, output, files, rows, machine, probe(abi, clang, source, Path(temp)))
            BASE["finish"](machine, nodes, output)
        (Path(temp) / "pkgmap").replace(directory / "pkgmap")
        pending.replace(target)
    print(f"Built {target} with pkg-static and {len(files) - 1} archives")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("arch", choices=repository.ABI)
    compiler = ROOT / ".tools/swift/usr/bin/clang"
    parser.add_argument("--clang", default=compiler if compiler.is_file() else "clang")
    parser.add_argument("--fetch", action="store_true", help="permit verified quarterly downloads")
    parser.add_argument("--include", action="append", default=[], help="stage another package archive")
    args = parser.parse_args()
    try:
        image(repository.ABI[args.arch], [*DEFAULTS, *args.include], args.fetch, args.clang)
    except (OSError, ValueError, subprocess.CalledProcessError, tarfile.TarError) as error:
        sys.exit(f"Could not stage pkg: {error}")
