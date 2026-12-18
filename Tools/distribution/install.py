"""Install a self-contained SwiftBSD QEMU guest into a new directory."""
import argparse
from contextlib import contextmanager
import fcntl
import hashlib
import json
import os
from pathlib import Path
import shlex
import shutil
import stat
import subprocess
import sys
import tempfile
import zipfile


def payload_path(root, name):
    path = Path(name)
    if (not path.parts or path.is_absolute() or ".." in path.parts or str(path) != name
            or name in ("data.raw", "manifest.json", ".running")):
        raise ValueError(f"Invalid path {name}")
    return root / path


def unpack(archive, root, manifest):
    for name, digest in manifest["sha256"].items():
        target = payload_path(root, name)
        target.parent.mkdir(parents=True, exist_ok=True)
        checksum = hashlib.sha256()
        with archive.open("payload/" + name) as src, target.open("xb") as dst:
            for block in iter(lambda: src.read(1 << 20), b""):
                checksum.update(block)
                dst.write(block)
        if checksum.hexdigest() != digest:
            raise ValueError(f"Checksum mismatch for {name}")
        target.chmod(0o500 if name in ("swiftbsd", "SwiftBSD.command") else 0o400)


def regular(path):
    info = path.lstat()
    if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1:
        raise ValueError(f"Expected a regular file with one link at {path}")
    return info


def read_file(path):
    expected = regular(path)
    stream = os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), "rb")
    if not os.path.samestat(expected, os.fstat(stream.fileno())):
        stream.close()
        raise ValueError(f"File changed during migration: {path}")
    return stream


def check_previous(root, arch):
    # Never execute the previous launcher, scripts or disk contents.
    with read_file(root / "manifest.json") as stream:
        previous = json.loads(stream.read(1 << 20))
    if not isinstance(previous, dict) or previous.get("format") != 1:
        raise ValueError("Unrecognized previous installation")
    if previous.get("arch") != arch:
        raise ValueError(f"Choose the {arch} installation to migrate package data")
    image = ".build/xfce-packages.elf" if arch == "arm64" else ".build/x86_64/XfcePackages.img"
    if previous.get("uefi"):
        image = "boot.raw"
    hashes = previous.get("sha256")
    if not isinstance(hashes, dict) or not {"swiftbsd", "Tools/data-disk.py", image} <= hashes.keys():
        raise ValueError("Incomplete previous installation manifest")
    for name, expected in hashes.items():
        path = payload_path(root, name)
        if path.resolve() != path:
            raise ValueError(f"Invalid previous installation path {name}")
        digest = hashlib.sha256()
        with read_file(path) as stream:
            for block in iter(lambda: stream.read(1 << 20), b""):
                digest.update(block)
        if digest.hexdigest() != expected:
            raise ValueError(f"Checksum mismatch in previous installation: {name}")


@contextmanager
def stopped(previous, target, arch):
    if previous is None:
        yield None
        return
    if previous.is_symlink() or not previous.is_dir():
        raise ValueError("Choose the original installation directory itself")
    root = previous.resolve()
    if root in target.resolve().parents:
        raise ValueError("Install outside the previous installation directory")
    # Share the launcher's exclusive lock across verification and publication.
    # An installation that has never booted may have no .running file yet.
    path = root / ".running"
    try:
        lock = path.open("xb")
        temporary = True
    except FileExistsError:
        lock = read_file(path)
        temporary = False
    with lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            raise ValueError("The previous installation is running. Shut it down first.") from None
        try:
            check_previous(root, arch)
            yield root / "data.raw"
        finally:
            if temporary:
                opened = os.fstat(lock.fileno())
                if opened.st_size == 0 and os.path.samestat(opened, path.lstat()):
                    path.unlink()


def install(source, target, gib=None, previous=None):
    if os.name != "posix" or sys.version_info < (3, 9):
        raise ValueError("Use Python 3.9 or newer on a Unix host")
    if "," in str(target.resolve()) or os.path.lexists(target):
        raise ValueError("Choose a new directory without commas. Existing paths are never replaced.")
    if not target.parent.is_dir():
        raise ValueError(f"Create the parent directory {target.parent} first")
    with zipfile.ZipFile(source) as archive:
        raw = archive.read("manifest.json")
        manifest = json.loads(raw)
        if manifest["format"] != 1 or manifest["arch"] not in ("arm64", "x86_64"):
            raise ValueError("Unrecognized SwiftBSD installer")
        print(f"SwiftBSD {manifest['revision']} for {manifest['arch']} with FreeBSD 15.2 and Xfce")
        with stopped(previous, target, manifest["arch"]) as disk:
            need = sum(entry.file_size for entry in archive.infolist()) + (256 << 20)
            if disk is not None:
                info = regular(disk)
                size, extra = divmod(info.st_size, 1 << 30)
                if extra or not 4 <= size <= 64:
                    raise ValueError("Invalid previous package disk size")
                if gib is not None and gib < size:
                    raise ValueError(f"Cannot shrink the previous {size} GiB disk")
                if gib is None:
                    gib = size
                need += info.st_blocks * 512
            elif gib is None:
                gib = 32
            if shutil.disk_usage(target.parent).free < need:
                raise ValueError(f"Installation requires at least {need >> 20} MiB of free disk space")
            print(f"Checking and installing the desktop into {target}", flush=True)
            target.mkdir(mode=0o700)
            try:
                with tempfile.TemporaryDirectory(dir=target) as tmp:
                    work = Path(tmp)
                    unpack(archive, work, manifest)
                    (work / "manifest.json").write_bytes(raw)
                    command = [sys.executable, "-I", work / "Tools/data-disk.py",
                               "--desktop", "--size-gib", str(gib)]
                    if disk is None:
                        command += [work / "data.raw"]
                    else:
                        # The new helper checks the source identity and both
                        # snapshot CRCs, copies live data sparsely, fsyncs and
                        # reads back the copy before publishing its filename.
                        command += ["--expand-to", work / "data.raw", disk]
                    subprocess.run(command, check=True)
                    # Publish the executable last. The volume is an ordinary
                    # new sparse file. Never open a user-supplied device.
                    for path in sorted(work.iterdir(), key=lambda p: p.name == "swiftbsd"):
                        path.rename(target / path.name)
            except BaseException:
                # Only remove a directory we created, and only if still empty.
                try:
                    target.rmdir()
                except OSError:
                    pass
                raise
    executable = shlex.quote(str(target.resolve() / "swiftbsd"))
    if previous is not None:
        print(f"Copied the intact package snapshots from {previous}. The previous installation is unchanged.")
    print(f"Installed a {gib} GiB sparse package disk at {target / 'data.raw'}")
    print(f"Launch Xfce with {executable}")
    if sys.platform == "darwin" and "SwiftBSD.command" in manifest["sha256"]:
        print(f"Or open {target / 'SwiftBSD.command'} in Finder.")
    print(f"Check two cold boots with {executable} --test")
    if manifest.get("uefi"):
        print("Requires QEMU with EDK2 firmware. Shut down from Xfce Terminal with sync && /sbin/reboot -pq.")
    else:
        print("Press Return in the host terminal to sync and shut down.")
    print("The guest logs in as root and has outbound IPv4. Use a trusted test environment.")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("destination", type=Path, help="new installation directory")
    parser.add_argument("--from-installation", type=Path, metavar="PATH",
                        help="copy package data and home from a stopped installation of the same architecture")
    parser.add_argument("--disk-gib", type=int,
                        help="sparse disk size, 4 through 64 GiB (default 32 or previous size)")
    args = parser.parse_args()
    if args.disk_gib is not None and not 4 <= args.disk_gib <= 64:
        parser.error("--disk-gib must be between 4 and 64")
    try:
        previous = args.from_installation
        install(sys.argv[0], args.destination.expanduser().absolute(), args.disk_gib,
                previous.expanduser().absolute() if previous else None)
    except (OSError, ValueError, KeyError, subprocess.CalledProcessError, zipfile.BadZipFile) as error:
        sys.exit(f"Installation failed. {error}")


if __name__ == "__main__":
    main()
