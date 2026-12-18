"""Install a self-contained SwiftBSD QEMU guest into a new directory."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import shlex
import shutil
import subprocess
import sys
import tempfile
import zipfile


def unpack(archive, root, manifest):
    for name, digest in manifest["sha256"].items():
        path = Path(name)
        if not path.parts or path.is_absolute() or ".." in path.parts or str(path) != name:
            raise ValueError(f"Invalid path {name}")
        target = root / path
        target.parent.mkdir(parents=True, exist_ok=True)
        checksum = hashlib.sha256()
        with archive.open("payload/" + name) as src, target.open("xb") as dst:
            for block in iter(lambda: src.read(1 << 20), b""):
                checksum.update(block)
                dst.write(block)
        if checksum.hexdigest() != digest:
            raise ValueError(f"Checksum mismatch for {name}")
        target.chmod(0o500 if name == "swiftbsd" else 0o400)


def install(source, target, gib):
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
        need = sum(entry.file_size for entry in archive.infolist()) + (256 << 20)
        if shutil.disk_usage(target.parent).free < need:
            raise ValueError(f"Installation requires at least {need >> 20} MiB of free disk space")
        print(f"Checking and installing the desktop into {target}", flush=True)
        target.mkdir(mode=0o700)
        try:
            with tempfile.TemporaryDirectory(dir=target) as tmp:
                work = Path(tmp)
                unpack(archive, work, manifest)
                (work / "manifest.json").write_bytes(raw)
                subprocess.run([sys.executable, "-I", work / "Tools/data-disk.py",
                                "--desktop", "--size-gib", str(gib), work / "data.raw"], check=True)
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
    print(f"Installed a {gib} GiB sparse package disk at {target / 'data.raw'}")
    print(f"Launch Xfce with {executable}")
    print(f"Check two cold boots with {executable} --test")
    if manifest.get("uefi"):
        print("Requires QEMU with EDK2 firmware. Shut down from Xfce Terminal with sync && /sbin/reboot -pq.")
    else:
        print("Press Return in the host terminal to sync and shut down.")
    print("The guest logs in as root and has outbound IPv4. Use a trusted test environment.")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("destination", type=Path, help="new installation directory")
    parser.add_argument("--disk-gib", type=int, default=32, help="sparse disk size, 4 through 64 GiB")
    args = parser.parse_args()
    if not 4 <= args.disk_gib <= 64:
        parser.error("--disk-gib must be between 4 and 64")
    try:
        install(sys.argv[0], args.destination.expanduser().absolute(), args.disk_gib)
    except (OSError, ValueError, KeyError, subprocess.CalledProcessError, zipfile.BadZipFile) as error:
        sys.exit(f"Installation failed. {error}")


if __name__ == "__main__":
    main()
