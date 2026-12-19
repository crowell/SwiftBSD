#!/usr/bin/env python3
"""Switch a fully shut-down x86_64 UTM VM between its console and Xfce disks.

Quit UTM first. Use a trusted local amd64 UFS console and the original
bdd3514 desktop seed or an already converted image with its checksum.

  python3 -B Tools/distribution/utm_desktop.py "SwiftBSD.utm" --seed SwiftBSD-amd64-ufs.qcow2 --fetch
  python3 -B Tools/distribution/utm_desktop.py "SwiftBSD.utm" --desktop disk.qcow2
  python3 -B Tools/distribution/utm_desktop.py "SwiftBSD.utm" --restore
  python3 -B Tools/distribution/utm_desktop.py "SwiftBSD.utm" --resume-desktop

This never starts UTM or boots the guest. Open the original .utm path to
use the selected system. Keep the sibling .utm.swiftbsd directory alongside
it. That directory holds the other system's complete configuration, EFI
variables and disk. Each system keeps its own changes after switching.
"""
import argparse
import ctypes
import fcntl
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import stat
import struct
import subprocess
import sys
import tempfile
import uuid

if __package__:
    from . import boot_installed as images, utm
else:
    import boot_installed as images
    import utm


# Darwin sys/stdio.h. Never emulate a swap with several renames. A power
# interruption between them could otherwise leave the VM without a disk.
SWAP = 0x02
EXCLUSIVE = 0x04


def rename(source, destination, flags):
    api = ctypes.CDLL(None, use_errno=True).renamex_np
    api.argtypes = (ctypes.c_char_p, ctypes.c_char_p, ctypes.c_uint)
    api.restype = ctypes.c_int
    if api(os.fsencode(source), os.fsencode(destination), flags):
        code = ctypes.get_errno()
        raise OSError(code, os.strerror(code), str(destination))


def require_quit():
    if sys.platform != "darwin":
        raise ValueError("This switch requires macOS and a local volume supporting atomic directory exchange")
    result = subprocess.run(["/usr/bin/pgrep", "-x", "UTM|UTM SE|UTM Virtual Machines"], capture_output=True)
    if result.returncode != 1:
        raise ValueError("Cannot confirm UTM is closed. Shut down the guest and quit UTM completely.")


def directory(path):
    if not stat.S_ISDIR(path.lstat().st_mode):
        raise ValueError(f"Expected a local directory without symlinks at {path}")


def digest(path):
    sha = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(2 << 20), b""):
            sha.update(chunk)
    return sha.hexdigest()


def check_image(path, *, variables=False):
    with path.open("rb") as stream:
        qcow = stream.read(4) == b"QFI\xfb"
    if variables and not qcow:
        if not 0 < path.stat().st_size <= 16 << 20:
            raise ValueError("Invalid raw EFI variables file")
        return
    images.standalone(path, "qcow2")
    info = json.loads(subprocess.check_output(["qemu-img", "info", "-f", "qcow2", "--output=json", path]))
    if info.get("snapshots"):
        raise ValueError("Disk snapshots or suspended state found. Use a cleanly shut-down VM without snapshots.")
    if info.get("dirty-flag") or info.get("encrypted"):
        raise ValueError("Expected a clean, unencrypted qcow2 image")
    subprocess.run(["qemu-img", "check", "-q", "-f", "qcow2", path], check=True)


def check_ufs(disk, work):
    # Inspect the private copy only. The release checksum identifies the
    # matching desktop build. Also reject unrelated disk layouts.
    table = work / "gpt.raw"
    subprocess.run(["qemu-img", "dd", "-f", "qcow2", "-O", "raw", "bs=512", "count=4096",
                    f"if={disk}", f"of={table}"], check=True)
    images.standalone(table, "raw")
    data = table.read_bytes()
    offset, count, stride = struct.unpack_from("<QII", data, 512 + 72)
    first, end = offset * 512, offset * 512 + count * stride
    esp = uuid.UUID("c12a7328-f81f-11d2-ba4b-00a0c93ec93b").bytes_le
    ufs = uuid.UUID("516e7cb6-6ecf-11d6-8ff8-00022d09712b").bytes_le
    if (not 2 <= offset <= 2048 or not 2 <= count <= 4096 or stride != 128 or end > len(data)
            or data[first:first + 16] != esp or data[first + 128:first + 144] != ufs
            or any(data[first + 256:end])):
        raise ValueError("Expected a native desktop with EFI and FreeBSD UFS partitions")


def signature(folder, image):
    data = folder / "Data"
    return [images.fingerprint(p.lstat()) for p in
            (folder, data, folder / "config.plist", data / "efi_vars.fd", data / image)]


def inspect(folder, *, expected=None):
    directory(folder)
    data = folder / "Data"
    directory(data)
    for parent in (folder, data):
        for entry in parent.iterdir():
            if entry.is_symlink() or re.search(r"suspend|saved[-_ ]?state|\.sav$", entry.name, re.I):
                raise ValueError(f"Unexpected link or saved state at {entry}")
    config = images.source(folder / "config.plist")
    variables = images.source(data / "efi_vars.fd")
    disk = images.source(utm.bundle_disk(folder))
    if disk.samefile(variables):
        raise ValueError("The disk and EFI variables must be separate files")
    files = (config, variables, disk)
    before = signature(folder, disk.name)
    for path in files:
        with path.open("rb") as stream:
            utm.require_idle(path, stream.fileno())
    try:
        settings = plistlib.loads(config.read_bytes())
        info = settings["Information"]
        name, vm_id = info["Name"], info["UUID"]
        uuid.UUID(vm_id)
        drive, = [d for d in settings["Drive"] if d["ImageType"] == "Disk"]
        drive_id = drive["Identifier"]
        if (settings["ConfigurationVersion"] != 4 or settings["QEMU"]["UEFIBoot"] is not True
                or drive.get("ReadOnly") or not isinstance(name, str) or not name.strip()
                or not re.fullmatch(r"[A-Za-z0-9_-]+", drive_id)
                or any(d["ImageType"] not in ("Disk", "CD") for d in settings["Drive"])
                or any(settings.get(k) for k in ("Suspended", "SavedState", "SuspendState"))):
            raise ValueError("Expected a stopped UEFI console with one writable system drive")
    except (AttributeError, KeyError, TypeError, plistlib.InvalidFileException) as exc:
        raise ValueError("Invalid UTM configuration") from exc
    hashes = [digest(path) for path in files]
    if expected is not None and hashes[-1] != expected:
        raise ValueError("Desktop disk checksum mismatch")
    check_image(variables, variables=True)
    check_image(disk)
    if before != signature(folder, disk.name):
        raise ValueError("A VM file changed during verification")
    return {"name": name, "uuid": vm_id, "image": disk.name, "drive": drive_id,
            "inode": disk.stat().st_ino, "sha256": hashes}, before


def desktop_config(original):
    cfg = utm.configuration("amd64", original["name"])
    cfg["Information"].update(UUID=original["uuid"], Notes="SwiftBSD native UFS desktop. Outbound NAT, no port forwards.")
    disk = cfg["Drive"][1]
    disk.update(Identifier=original["drive"], ImageName=original["image"])
    cfg["Drive"] = [disk]
    cfg["QEMU"]["AdditionalArguments"] = [
        "-serial null", utm.USER_NETDEV, utm.AMD64_NIC,
        f"-device virtio-blk-pci,disable-modern=on,addr=0x05,drive=drive{original['drive']},"
        "serial=SwiftBSD-root,bootindex=1",
    ]
    return cfg


def prepare(bundle, archive, original, source):
    source = images.source(source)
    if images.image_format(source) != "qcow2" or any(p.suffix.lower() == ".utm" for p in source.parents):
        raise ValueError("Supply a standalone desktop .qcow2 outside any VM")
    checksum = images.source(source.with_name(source.name + ".sha256"))
    expected = checksum.read_text().strip()
    if not re.fullmatch(r"[A-Fa-f0-9]{64}(?:  " + re.escape(source.name) + r")?", expected):
        raise ValueError("Expected the matching SHA-256 sidecar for this desktop")
    with tempfile.TemporaryDirectory(dir=bundle.parent, prefix=".utm-desktop-") as tmp:
        work = Path(tmp)
        staged = work / "profiles"
        staged.mkdir(mode=0o700)
        desktop = staged / "alternate"
        data = desktop / "Data"
        data.mkdir(parents=True)
        disk = data / original["image"]
        images.stage(source, disk, guard=utm.require_idle)
        shutil.copyfile(utm.RESOURCES / "edk2-i386-vars.fd", data / "efi_vars.fd")
        with (desktop / "config.plist").open("xb") as stream:
            plistlib.dump(desktop_config(original), stream)
        alternate, checks = inspect(desktop, expected=expected[:64].lower())
        check_ufs(disk, work)
        for file in (desktop / "config.plist", data / "efi_vars.fd", disk):
            with file.open("rb") as stream:
                os.fsync(stream.fileno())
        save(staged, {"console": original, "desktop": alternate})
        # Publish outside the UTM bundle. UTM can delete unreferenced disks
        # in Data when saving a configuration. Never replace a prior backup.
        rename(staged, archive, EXCLUSIVE)
        return alternate, checks


def save(archive, state):
    with tempfile.NamedTemporaryFile(dir=archive, delete=False) as stream:
        stream.write(json.dumps(state).encode())
        stream.flush()
        os.fsync(stream.fileno())
    os.replace(stream.name, archive / "profiles.json")


def convert(bundle, archive, current, before, seed, fetch):
    import platform
    if __package__:
        from . import console_to_xfce
    else:
        import console_to_xfce
    arch = "arm64" if platform.machine() in ("arm64", "aarch64") else "amd64"
    with tempfile.TemporaryDirectory(dir=bundle.parent, prefix=".convert-") as tmp:
        out = Path(tmp) / "prepared.qcow2"
        console_to_xfce.prepare(argparse.Namespace(
            image=bundle, seed=seed, output=out, helper_arch=arch, fetch=fetch))
        require_quit()
        if signature(bundle, current["image"]) != before:
            raise ValueError("The original VM changed while preparing the desktop")
        print("Saving the console and selecting the desktop copy", flush=True)
        return prepare(bundle, archive, current, out)


def switch(bundle, *, desktop=None, restore=False, seed=None, fetch=False, expect_uuid=None):
    require_quit()
    if sum(map(bool, (desktop, restore, seed))) > 1:
        raise ValueError("Choose a desktop or restore the console")
    bundle = bundle.expanduser().absolute()
    if bundle.suffix.lower() != ".utm" or any(p.suffix.lower() == ".utm" for p in bundle.resolve().parents):
        raise ValueError("Select a top-level, fully stopped .utm bundle")
    directory(bundle)
    archive = bundle.with_name(bundle.name + ".swiftbsd")
    fd = os.open(bundle, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        source, destination = ("desktop", "console") if restore else ("console", "desktop")
        if (desktop or seed) and os.path.lexists(archive):
            raise ValueError("Profiles already exist. Use --resume-desktop or --restore.")
        current, before = inspect(bundle)
        if expect_uuid and uuid.UUID(current["uuid"]) != uuid.UUID(str(expect_uuid)):
            raise ValueError("This launcher was made for a different UTM machine")
        if seed:
            incoming, pending = convert(bundle, archive, current, before, seed, fetch)
        elif desktop:
            incoming, pending = prepare(bundle, archive, current, desktop)
        directory(archive)
        state = json.loads(images.source(archive / "profiles.json").read_bytes())
        alternate = archive / "alternate"
        if not (desktop or seed):
            incoming, pending = inspect(alternate)
        if (not isinstance(state, dict) or set(state) != {"console", "desktop"}
                or not all(isinstance(p, dict) for p in state.values())):
            raise ValueError("Invalid saved profile metadata")
        if incoming != state[destination]:
            raise ValueError("The saved profile changed or the requested system is already selected.")
        if (current["inode"] != state[source].get("inode")
                or any(current[key] != state[source].get(key) or current[key] != incoming[key]
                       for key in ("name", "uuid", "drive", "image"))):
            raise ValueError("The active VM identity or disk changed. Both profiles are intact.")
        # Record the current machine's new disk and EFI contents before
        # switching. On an interrupted or failed swap the saved machine is
        # still intact and the same operation can be retried.
        state[source] = current
        save(archive, state)
        for folder in (bundle, alternate):
            disk = folder / "Data" / current["image"]
            with disk.open("rb") as stream:
                utm.require_idle(disk, stream.fileno())
        require_quit()
        if (not os.path.samestat(os.fstat(fd), bundle.lstat())
                or signature(bundle, current["image"]) != before
                or signature(alternate, incoming["image"]) != pending):
            raise ValueError("VM changed during the operation")
        rename(bundle, alternate, SWAP)
    finally:
        os.close(fd)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("bundle", type=Path)
    parser.add_argument("--expect-uuid", type=uuid.UUID, help="refuse a different UTM machine")
    parser.add_argument("--fetch", action="store_true", help="fetch missing pinned FreeBSD helper media")
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--seed", type=Path, help="convert a private copy using the factory amd64 UFS seed")
    mode.add_argument("--desktop", type=Path, help="import and select a new desktop image")
    mode.add_argument("--restore", action="store_true", help="select the original console")
    mode.add_argument("--resume-desktop", action="store_true", help="select the previously imported desktop")
    args = parser.parse_args()
    try:
        switch(args.bundle, desktop=args.desktop, restore=args.restore, seed=args.seed,
               fetch=args.fetch, expect_uuid=args.expect_uuid)
    except (OSError, ValueError, KeyError, subprocess.SubprocessError) as error:
        sys.exit(str(error))
    print(f"Selected {'console' if args.restore else 'desktop'}. Open {args.bundle} in UTM when ready.")


if __name__ == "__main__":
    main()
