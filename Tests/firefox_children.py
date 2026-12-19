#!/usr/bin/env python3
"""Clone an installed package disk and exercise Firefox children in ARM64 HVF."""
import argparse
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
from types import SimpleNamespace

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "Tools/desktop"))
import smoke
import session


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--disk", type=Path, required=True)
    parser.add_argument("--kernel", type=Path, required=True)
    parser.add_argument("--qemu", default=shutil.which("qemu-system-aarch64"))
    parser.add_argument("--cpus", type=int, default=4)
    parser.add_argument("--tmux", action="store_true")
    parser.add_argument("--visual", action="store_true")
    parser.add_argument("--apps", action="store_true")
    args = parser.parse_args()
    source = args.disk.resolve()
    if not source.is_file() or not args.kernel.is_file() or not args.qemu:
        parser.error("kernel, source disk and QEMU executable must exist")
    directory = ROOT / ".build/xfce/aarch64"
    clone = tempfile.TemporaryDirectory(dir=directory)
    disk = Path(clone.name) / "disposable.raw"
    try:
        subprocess.run(["cp", "-c", source, disk], check=True)
    except BaseException:
        clone.cleanup()
        raise
    profile = SimpleNamespace(
        arch="arm64", cpus=args.cpus, accel="hvf", qemu=args.qemu,
        packages=True, system=True, xfce=True, x11=True, hold=False, online=True,
        online_firefox=False, firefox=False, firefox_gui=False, apps=False, http=False,
        vnc=None, boot_check=None, reopen=False, disk_gib=None, data_disk=disk,
        kernel=args.kernel.resolve(),
    )
    original_prepare = smoke.prepare_disk
    original_graphics = smoke.graphics
    smoke.prepare_disk = lambda _args, _serial: disk

    def inspect(console, directory, _args, _http=None):
        session.prepare(console, persistent=True)
        smoke.start_xorg(console)
        session.launch(console, directory)
        if args.apps:
            session.open_desktop_apps(console, directory)
        console.run("pkg info -e firefox")
        console.run("firefox --version")
        if args.visual:
            session.check_firefox(console, directory)
            log = "/data/firefox-run.log"
        else:
            console.run("mkdir -p /data/firefox-repro && chmod 700 /data/firefox-repro")
            console.send("firefox --no-remote -profile /data/firefox-repro "
                         "file:///usr/local/share/swiftbsd/index.html "
                         ">/data/firefox-repro.log 2>&1 & browser=$!")
            for _ in range(20):
                console.until(None, timeout=1)
            log = "/data/firefox-repro.log"
        console.run("ps -axo pid,ppid,comm | grep -E 'firefox|PID'", diagnostic=True)
        console.run("tail -c 5000 " + log, diagnostic=True)
        console.run("! grep -q 'exited on signal 11' " + log)
        console.run("xwininfo -root -tree | grep -i firefox", diagnostic=True)
        if args.tmux:
            console.run("pkg info -e tmux || pkg install -y tmux", diagnostic=True)
            console.run("pkg info -e tmux")
            console.run("tmux -L swiftbsd-repro -f /dev/null new-session -d -s test")
            console.run("tmux -L swiftbsd-repro list-sessions", b"test: 1 windows")
            console.run("tmux -L swiftbsd-repro kill-server")
        console.run("sync")

    smoke.graphics = inspect
    try:
        with tempfile.TemporaryDirectory(dir=directory) as temp:
            smoke.smoke(profile, directory, Path(temp))
    finally:
        smoke.prepare_disk = original_prepare
        smoke.graphics = original_graphics
        clone.cleanup()


if __name__ == "__main__":
    main()
