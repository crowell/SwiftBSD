#!/usr/bin/env python3
"""Upgrade an amd64 SwiftBSD UFS console in its existing UTM machine.

Use only a trusted, fully stopped console with no snapshots. Quit UTM first.
Only the system disk is exchanged. Networking, VM identity, settings and
firmware stay in place. Keep the sibling .utm.console-upgrade directory.
The two disk versions retain separate changes after the first switch.
For another upgrade, add --backup-tag startx1 to all three commands. This
keeps the previous backup and creates .utm.console-upgrade-startx1 beside
the VM. Restore in reverse upgrade order and resume in upgrade order.

  python3 -B Tools/distribution/utm_upgrade.py SwiftBSD.utm --app BOOTX64.EFI --manifest native-login.bin --fetch
  python3 -B Tools/distribution/utm_upgrade.py SwiftBSD.utm --restore
  python3 -B Tools/distribution/utm_upgrade.py SwiftBSD.utm --resume

The upgrade boots offline checks on private copies. This never opens UTM.
"""
import argparse
import fcntl
import json
import os
from pathlib import Path
import platform
import re
import subprocess
import sys
import tempfile
import uuid

if __package__:
    from . import upgrade_console as console, utm_desktop as profiles
else:
    import upgrade_console as console
    import utm_desktop as profiles


def record(profile):
    return {"inode": profile["inode"], "sha256": profile["sha256"][-1]}


def prepare(bundle, archive, profile, before, app, manifest, previous_app, fetch, min_disk_gib):
    # Keep the pending disk outside Data. UTM may remove files there that
    # aren't referenced by config.plist when saving its settings.
    with tempfile.TemporaryDirectory(dir=bundle.parent, prefix=".upgrade-") as tmp:
        staged = Path(tmp) / "disks"
        staged.mkdir(mode=0o700)
        disk = staged / "alternate.qcow2"
        console.upgrade(argparse.Namespace(
            image=bundle, output=disk, fs="ufs", app=app, manifest=manifest,
            previous_app=previous_app, fetch=fetch, accel="auto", min_disk_gib=min_disk_gib,
            helper_arch="arm64" if platform.machine() in ("arm64", "aarch64") else "amd64"))
        profiles.require_quit()
        if profiles.signature(bundle, profile["image"]) != before:
            raise ValueError("The original VM changed during the upgrade")
        profiles.save(staged, {
            "uuid": profile["uuid"], "drive": profile["drive"], "image": profile["image"],
            "original": record(profile),
            "updated": {"inode": disk.stat().st_ino, "sha256": profiles.digest(disk)},
        })
        # If interrupted here, both disks exist. --resume finishes the swap.
        profiles.rename(staged, archive, profiles.EXCLUSIVE)


def switch(bundle, *, app=None, manifest=console.MANIFEST, previous_app=None,
           fetch=False, restore=False, expect_uuid=None, min_disk_gib=None, backup_tag=None):
    profiles.require_quit()
    bundle = bundle.expanduser().absolute()
    if bundle.suffix.lower() != ".utm" or any(p.suffix.lower() == ".utm" for p in bundle.resolve().parents):
        raise ValueError("Choose a top-level .utm console")
    if app and restore:
        raise ValueError("Choose an upgrade or a restore")
    if min_disk_gib is not None and not app:
        raise ValueError("--min-disk-gib requires --app")
    suffix = ".console-upgrade"
    if backup_tag is not None:
        if not isinstance(backup_tag, str) or not re.fullmatch(r"[a-z0-9][a-z0-9_-]{0,31}", backup_tag):
            raise ValueError("Invalid --backup-tag. Use a name like startx1.")
        suffix += "-" + backup_tag
    profiles.directory(bundle)
    archive = bundle.with_name(bundle.name + suffix)
    fd = os.open(bundle, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        # A console paired after this upgrade retains its disk identity.
        # Allow rollback after restoring that console. The active inode
        # check below rejects a desktop or an unrelated replacement disk.
        if app and os.path.lexists(bundle.with_name(bundle.name + ".swiftbsd")):
            raise ValueError("A paired Xfce VM needs a separate console copy for upgrades")
        if app and os.path.lexists(archive):
            raise ValueError("An upgrade already exists. Use --resume or --restore.")
        current, before = profiles.inspect(bundle)
        if expect_uuid and uuid.UUID(current["uuid"]) != uuid.UUID(str(expect_uuid)):
            raise ValueError("This launcher was made for a different UTM machine")
        if app:
            prepare(bundle, archive, current, before, app, manifest, previous_app, fetch, min_disk_gib)

        profiles.directory(archive)
        metadata = console.images.source(archive / "profiles.json")
        state = json.loads(metadata.read_bytes())
        outgoing, incoming = ("updated", "original") if restore else ("original", "updated")
        if (not isinstance(state, dict) or any(state.get(k) != current[k] for k in ("uuid", "drive", "image"))
                or not isinstance(state.get(outgoing), dict)
                or state[outgoing].get("inode") != current["inode"]):
            raise ValueError("The VM changed or the requested disk is already selected")

        live = bundle / "Data" / current["image"]
        other = console.images.source(archive / "alternate.qcow2")
        pending = console.images.fingerprint(other.lstat())
        if state.get(incoming) != {"inode": other.stat().st_ino, "sha256": profiles.digest(other)}:
            raise ValueError("Saved disk changed. Leaving both disks in place.")
        profiles.check_image(other)
        # Refresh the outgoing digest for changes made while the disk was
        # active. A failed swap still leaves both disks in their old places.
        state[outgoing] = record(current)
        profiles.save(archive, state)
        with live.open("rb") as src, other.open("rb") as dest:
            for path, stream in ((live, src), (other, dest)):
                console.utm.require_idle(path, stream.fileno())
            profiles.require_quit()
            if (not os.path.samestat(os.fstat(fd), bundle.lstat())
                    or profiles.signature(bundle, current["image"]) != before
                    or console.images.fingerprint(other.lstat()) != pending):
                raise ValueError("A disk or VM changed during the switch")
            profiles.rename(live, other, profiles.SWAP)
    finally:
        os.close(fd)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("bundle", type=Path)
    parser.add_argument("--expect-uuid", type=uuid.UUID, help="refuse a different UTM machine")
    parser.add_argument("--manifest", type=Path, default=console.MANIFEST)
    parser.add_argument("--previous-app", type=Path, help="prior trusted EFI for a custom build")
    parser.add_argument("--min-disk-gib", type=int,
                        help="with --app, expand a smaller UFS copy to this size (4–64 GiB)")
    parser.add_argument("--backup-tag",
                        help="name this upgrade and use the same name for --restore and --resume")
    parser.add_argument("--fetch", action="store_true", help="download missing pinned FreeBSD helper media")
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--app", type=Path, help="prepare and select a copy with this console EFI")
    mode.add_argument("--restore", action="store_true", help="select the original disk")
    mode.add_argument("--resume", action="store_true", help="select the upgraded disk")
    args = parser.parse_args()
    try:
        switch(args.bundle, app=args.app, manifest=args.manifest, previous_app=args.previous_app,
               fetch=args.fetch, restore=args.restore, expect_uuid=args.expect_uuid,
               min_disk_gib=args.min_disk_gib, backup_tag=args.backup_tag)
    except (OSError, ValueError, RuntimeError, subprocess.SubprocessError) as error:
        sys.exit(str(error))
    print(f"Selected the {'original' if args.restore else 'upgraded'} disk. Open {args.bundle} in UTM when ready.")


if __name__ == "__main__":
    main()
