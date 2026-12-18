#!/usr/bin/env python3
"""Start the installed SwiftBSD desktop or its serial console."""
import argparse
import fcntl
import hashlib
import json
import os
from pathlib import Path
import secrets
import subprocess
import sys
import tempfile

sys.dont_write_bytecode = True
ROOT = Path(__file__).resolve().parent
sys.path.insert(0, str(ROOT / "Tools"))
import run


def verify(manifest):
    for name, digest in manifest["sha256"].items():
        path = ROOT / name
        if path.resolve() != path or ROOT not in path.parents or not path.is_file():
            raise ValueError(f"Missing or invalid installation file {name}")
        h = hashlib.sha256()
        with path.open("rb") as stream:
            for block in iter(lambda: stream.read(1 << 20), b""):
                h.update(block)
        if h.hexdigest() != digest:
            raise ValueError(f"Installed file changed: {name}")
    print("Verified installed runtime, kernels and FreeBSD desktop image.", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--test", action="store_true", help="check the installed desktop and home across two offline boots")
    mode.add_argument("--verify", action="store_true", help="verify checksums and persistent disk without booting")
    mode.add_argument("--console", action="store_true", help="boot to a serial login without opening Xfce")
    mode.add_argument("--firefox", action="store_true", help="open an installed Firefox and Xfce Terminal")
    parser.add_argument("--accel", choices=("auto", "tcg", "hvf"), default="auto")
    parser.add_argument("--qemu", help="path to the QEMU system emulator")
    options = parser.parse_args()
    manifest = json.loads((ROOT / "manifest.json").read_bytes())
    arch = manifest["arch"]
    print(f"SwiftBSD {manifest['revision']} on {arch} with FreeBSD 15.2 userland", flush=True)
    disk = ROOT / "data.raw"
    if "," in str(ROOT) or disk.is_symlink() or not disk.is_file():
        raise ValueError("Use an installation path without commas and an existing regular data.raw")
    # Do not launch a second boot between the two persistence checks.
    with (ROOT / ".running").open("a") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            raise ValueError("This SwiftBSD installation is already running") from None
        if options.verify or options.test:
            verify(manifest)
        if options.verify:
            subprocess.run([sys.executable, "-I", ROOT / "Tools/data-disk.py", "--desktop",
                            "--check", disk], check=True)
            return
        args = run.parse(["--arch", arch, "--accel", options.accel, "--packages", "--online",
                          "--data-disk", str(disk), "--firefox" if options.firefox else "--apps"])
        args.smoke = options.test or options.console
        args.qemu = options.qemu
        args.qemu = run.emulator(args)
        args.hold = args.x11 = args.xfce = True
        args.kernel = args.vnc = args.disk_gib = None
        args.http = args.diagnose = args.reopen = False
        args.boot_check = secrets.token_hex(12) if options.test else None
        directory = ROOT / ".build/xfce" / run.stage.repository.ABI[arch]
        print(f"Using {args.qemu} with {args.accel}. Persistent storage is {disk}.", flush=True)
        if not options.test:
            print("The guest can reach external networks and the host via IPv4. Use trusted code.", flush=True)
        if options.console:
            argv = run.smoke.command(args, directory, directory / "unused")
            i = argv.index("-qmp")
            argv[i:i+4] = ["-display", "none", "-serial", "stdio"]
            print("Log in as root. Run sync and then /sbin/reboot -pq to exit.", flush=True)
            subprocess.run(argv, check=True)
            return
        for boot in range(2 if options.test else 1):
            args.reopen = bool(boot)
            with tempfile.TemporaryDirectory(dir=directory) as work:
                run.smoke.smoke(args, directory, Path(work))
        if options.test:
            print("PASS installed Xfce, terminal, browser and home persistence across two QEMU boots")


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, RuntimeError, run.Problem, subprocess.CalledProcessError) as error:
        sys.exit(f"SwiftBSD could not start. {error}")
