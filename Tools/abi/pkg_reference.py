#!/usr/bin/env python3
"""Exercise verified FreeBSD packages in a disposable GENERIC guest. Offline by default."""
import argparse
import hashlib
import io
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tarfile
import tempfile
import zipfile

import reference
sys.path.insert(0, str(reference.ROOT / "Tools"))
import packages

PROGRAMS = ("pkg", "tree", "unzip", "jq")
GUEST = r"""
# pkg -r redirects package files but its scriptlets still run in the
# calling root. Give pkg a real guest chroot so service ldconfig uses a
# writable /var/run and discovers the installed libraries. Only the guest
# shell, service scripts, loader and other base tools are shared read-only.
mkdir -p /tmp/target/dev /tmp/target/var/run /tmp/target/var/tmp /tmp/target/tmp /tmp/target/usr/local
for d in /bin /sbin /etc /lib /libexec /usr/bin /usr/lib /usr/libexec /usr/sbin /usr/share; do
    mkdir -p "/tmp/target$d"
    mount -t nullfs -o ro "$d" "/tmp/target$d"
done
mount -t devfs devfs /tmp/target/dev
mv *.pkg sample.zip /tmp/target/tmp/
chroot /tmp/target /bin/sh -eu <<'PKG_TEST'
cd /tmp
mkdir config repo cache db
tar -xOf pkg.pkg '*/sbin/pkg-static' > /tmp/pkg-static
chmod 755 /tmp/pkg-static
version=$(/tmp/pkg-static -v)
echo "pkg-static $version"
test -n "$version"

export PKG_DBDIR=/tmp/db PKG_CACHEDIR=/tmp/cache
pkg() {
    /tmp/pkg-static -R /tmp/config "$@"
}
check_install() {
    pkg info
    pkg info -e tree
    pkg info -e unzip
    pkg check -s -a
    /usr/local/bin/tree --version
    /usr/local/bin/tree /usr/local/bin
    test "$(/usr/local/bin/unzip -p sample.zip sample.txt)" = swiftbsd
}
remove_packages() {
    pkg delete -y tree unzip
    test ! -e /usr/local/bin/tree
    test ! -e /usr/local/bin/unzip
    remaining=$(pkg info -q)
    test -z "$remaining"
}
mv tree.pkg unzip.pkg jq.pkg oniguruma.pkg /tmp/repo/
pkg add /tmp/repo/tree.pkg /tmp/repo/unzip.pkg
check_install
remove_packages
echo PKG-ADD-PASS
# Build a local catalogue from the authenticated packages.
pkg repo /tmp/repo
printf '%s\n' 'Local: { url: "file:///tmp/repo", enabled: true }' > /tmp/config/Local.conf
pkg update -f
pkg install -y tree unzip
check_install
remove_packages
echo PKG-REPO-PASS

# Only request jq. oniguruma must be discovered automatically. The two
# packages rebuild the runtime linker cache from their own scriptlets.
test ! -e /var/run/ld-elf.so.hints
pkg install -y jq
pkg info -e jq
pkg info -e oniguruma
test "$(pkg query '%a' jq)" = 0
test "$(pkg query '%a' oniguruma)" = 1
pkg check -s -a
test -s /var/run/ld-elf.so.hints
/sbin/ldconfig -r > /tmp/hints
grep -F /usr/local/lib/libjq.so /tmp/hints
grep -F /usr/local/lib/libonig.so /tmp/hints
answer=$(echo '[21,21]' | /usr/local/bin/jq 'add')
test "$answer" = 42
match=$(echo '["SwiftBSD"]' | /usr/local/bin/jq -r '.[] | select(test("^Swift"))')
test "$match" = SwiftBSD
echo "jq add=$answer regex=$match"
pkg delete -y jq
test ! -e /usr/local/bin/jq
pkg info -e oniguruma
pkg autoremove -y
remaining=$(pkg info -q)
test -z "$remaining"
for file in /usr/local/lib/libjq.so* /usr/local/lib/libonig.so*; do
    test ! -e "$file"
    test ! -L "$file"
done
echo PKG-JQ-PASS
PKG_TEST
echo REFERENCE-DONE
"""


ONLINE = r"""
ifconfig lo0 127.0.0.1 up
ifconfig vtnet0 10.0.2.15/24 up
route add default 10.0.2.2
mkdir -p /tmp/target/dev /tmp/target/var/run /tmp/target/var/tmp /tmp/target/tmp /tmp/target/usr/local /tmp/target/data /tmp/target/root
for d in /bin /sbin /lib /libexec /usr/bin /usr/lib /usr/libexec /usr/sbin /usr/share; do
    mkdir -p "/tmp/target$d"
    mount -t nullfs -o ro "$d" "/tmp/target$d"
done
mount -t devfs devfs /tmp/target/dev
mkdir /tmp/target/etc
tar -C /etc -cf - . | tar -C /tmp/target/etc -xf -
unlink /tmp/target/etc/resolv.conf 2>/dev/null || true
echo 'nameserver 10.0.2.3' >/tmp/target/etc/resolv.conf
mv pkg.pkg /tmp/target/tmp/
# script(1) can consume the calling shell's unread input. Give the
# chroot a script file and keep stdin separate from its program text.
cat >/tmp/target/tmp/online.sh <<'PKG_TEST'
export PATH=/usr/local/bin:/usr/local/sbin:/bin:/sbin:/usr/bin:/usr/sbin
export HOME=/root TERM=xterm
cd /tmp
tar -xOf pkg.pkg '*/sbin/pkg-static' >/tmp/pkg-static
chmod 755 /tmp/pkg-static
mkdir /data/cache /data/pkgdb /tmp/ports
# Match the networked Xfce profile. Keep the stock FreeBSD-ports
# repository, its TLS verification and its trusted signing keys.
echo 'FreeBSD-ports-kmods: { enabled: no }' >/tmp/ports/FreeBSD.conf
cat > /tmp/pkg.conf <<'CONF'
PKG_DBDIR: "/data/pkgdb"
PKG_CACHEDIR: "/data/cache"
REPOS_DIR: ["/etc/pkg", "/tmp/ports"]
PKG_RWHICH_DATABASE: no
PKG_ENV: { TMPDIR: "/data/cache" }
IP_VERSION: 4
CONF
export PKG_CONFIG_FILE=/tmp/pkg.conf
pkg() { /tmp/pkg-static "$@"; }
date
pkg -v
cat /etc/pkg/FreeBSD.conf
ls /usr/share/keys/pkg/trusted
pkg -vv | tail -30
pkg update -f
echo STOCK-UPDATE-PASS
date
"""


EDITORS = r"""
pkg -o REPO_AUTOUPDATE=false install -y libdeflate
test "$(stat -f %i /usr/local/bin/libdeflate-gzip)" = "$(stat -f %i /usr/local/bin/libdeflate-gunzip)"
test "$(stat -f %l /usr/local/bin/libdeflate-gzip)" = 2
echo STOCK-HARDLINK-PASS
pkg -o REPO_AUTOUPDATE=false install -y neovim vim
pkg info -e neovim
pkg info -e vim
pkg check -s -a
pkg query '%n-%v' neovim vim
echo STOCK-INSTALL-PASS
date
nvim --version | head -4
vim --version | head -5
nvim --headless -u NONE -i NONE -c 'call writefile(["hello"], "/tmp/hi")' -c 'qa!'
test "$(cat /tmp/hi)" = hello
vim -Nu NONE -i NONE -es -c 'call writefile(["ok"], "/tmp/vim")' -c 'qa!'
test "$(cat /tmp/vim)" = ok
echo STOCK-HEADLESS-PASS
# Run the desktop save commands on an actual guest PTY. No X server is needed.
timeout 20 script -eq /dev/null nvim -u NONE -i NONE -n -c 'call setline(1, "Neovim")' \
    -c 'wq! /data/nvim-test' >/tmp/nvim.log 2>&1 || { tail -c 1200 /tmp/nvim.log; exit 3; }
timeout 20 script -eq /dev/null vim -Nu NONE -i NONE -n -c 'call setline(1, "Vim")' \
    -c 'wq! /data/vim-test' >/tmp/vim.log 2>&1 || { tail -c 1200 /tmp/vim.log; exit 4; }
sync
cat /data/nvim-test /data/vim-test
test "$(cat /data/nvim-test)" = Neovim
test "$(cat /data/vim-test)" = Vim
echo STOCK-EDITOR-PASS
"""


FIREFOX = r"""
# Install against a clean database. Measure the complete dependency
# closure, including generated cache files and the repository database.
pkg -o REPO_AUTOUPDATE=false install -y firefox
pkg info -e firefox
pkg query '%n-%v' firefox
echo STOCK-INSTALL-PASS
date
df -ki /usr/local
for d in /usr/local /data/cache /data/pkgdb /var; do
    echo "STOCK-SIZE $d $(du -sk "$d" | awk '{print $1}') KiB $(find "$d" -print | wc -l) entries"
done
echo "STOCK-PACKAGES $(pkg info -q | wc -l)"
pkg check -d -a
pkg check -s -a
echo STOCK-CHECK-PASS
date
timeout 45 /usr/local/bin/firefox --version > /tmp/firefox-version 2>&1 || { cat /tmp/firefox-version; exit 5; }
cat /tmp/firefox-version
grep -q '^Mozilla Firefox ' /tmp/firefox-version
echo STOCK-FIREFOX-PASS
"""


ONLINE_END = r"""
PKG_TEST
chroot /tmp/target /bin/sh -eu /tmp/online.sh </dev/null
echo REFERENCE-DONE
"""


def payload(path, cpu, *, editors=False, firefox=False):
    online = editors or firefox
    abi = "aarch64" if cpu == "arm64" else "amd64"
    sources = packages.verified(abi, ("pkg",) if online else PROGRAMS, fetch=False)
    script = ["#!/bin/sh", "set -eu", "ulimit -c 0", "cd /tmp"]
    with tarfile.open(path, mode="w", format=tarfile.USTAR_FORMAT) as archive:
        def add(name, data):
            entry = tarfile.TarInfo(name)
            entry.size, entry.mode = len(data), 0o644
            archive.addfile(entry, io.BytesIO(data))

        # The same executable runs from the SwiftBSD package image.
        if not online:
            add("pkgmap", (packages.cache(abi) / "pkgmap").read_bytes())
            script.extend(["chmod 755 pkgmap", "./pkgmap", "./pkgmap --quota /tmp"])
        # Include the complete authenticated closure, including jq's dependency.
        for name, source in sources.items():
            data = source.read_bytes()
            add(name + ".pkg", data)
            script.append(f'test "$(sha256 -q {name}.pkg)" = {hashlib.sha256(data).hexdigest()}')
        if online:
            test = FIREFOX if firefox else EDITORS
            add("run.sh", ("\n".join(script) + "\n" + ONLINE + test + ONLINE_END).encode("ascii"))
            return
        sample = io.BytesIO()
        with zipfile.ZipFile(sample, "w") as fixture:
            fixture.writestr(zipfile.ZipInfo("sample.txt"), b"swiftbsd", zipfile.ZIP_DEFLATED)
        add("sample.zip", sample.getvalue())
        add("run.sh", ("\n".join(script) + "\n" + GUEST).encode("ascii"))


def main():
    parser = argparse.ArgumentParser(description=__doc__,
                                     epilog="Requires cached reference media and verified pkg inputs.")
    parser.add_argument("cpu", choices=reference.RELEASE)
    live = parser.add_mutually_exclusive_group()
    live.add_argument("--online-firefox", action="store_true",
                      help="install Firefox from quarterly in an 8 GiB guest with a 6 GiB UFS2 volume")
    live.add_argument("--online-editors", action="store_true",
                      help="enable guest networking to install Neovim and Vim from signed FreeBSD quarterly")
    parser.add_argument("--firmware", type=Path, default=os.getenv("QEMU_FIRMWARE"))
    parser.add_argument("--qemu")
    parser.add_argument("--accel", choices=("auto", "hvf", "tcg"), default="auto")
    args = parser.parse_args()
    arm = args.cpu == "arm64"
    qemu = shutil.which(args.qemu or ("qemu-system-aarch64" if arm else "qemu-system-x86_64"))
    if not qemu:
        parser.error("Install the matching QEMU emulator")
    firmware = args.firmware or Path(qemu).resolve().parents[1] / "share/qemu"
    reference.CACHE.mkdir(exist_ok=True, parents=True)
    with tempfile.TemporaryDirectory(dir=reference.CACHE) as temp:
        work = Path(temp)
        disk = reference.media(args.cpu, False, work)
        path = work / "packages.tar"
        firefox = args.online_firefox
        online = args.online_editors or firefox
        payload(path, args.cpu, editors=args.online_editors, firefox=firefox)
        # The swap-backed UFS memory disk and the package working set share guest RAM.
        if firefox:
            memory, volume, timeout = 8192, 6144, 1500
        elif online:
            memory, volume, timeout = 3072, 1600, 300
        else:
            memory, volume, timeout = 1536, 64, 300
        argv = reference.command(args.cpu, qemu, firmware, disk, path, args.accel,
                                 online=online, memory_mib=memory)
        prefix = "firefox-" if firefox else "editors-" if online else "pkg-"
        log = reference.CACHE / (prefix + args.cpu + ".log")
        print(f"Booting FreeBSD {args.cpu} for package tests, log {log}", flush=True)
        output = reference.run(args.cpu, argv, log, volume_mib=volume, timeout=timeout)
        lines = output.splitlines()
        # pkg may exit successfully even if a script failed to run.
        if any(message in output for message in (b"pkg:", b"pkg-static:", b"ldconfig:")):
            raise RuntimeError(f"Unexpected pkg diagnostic, see {log}")
        if firefox:
            markers = (b"STOCK-UPDATE-PASS", b"STOCK-INSTALL-PASS", b"STOCK-CHECK-PASS", b"STOCK-FIREFOX-PASS")
            tests = "quarterly Firefox install, checksums, dependencies and version"
            for line in lines:
                if line.startswith((b"STOCK-SIZE ", b"STOCK-PACKAGES ", b"Mozilla Firefox ")):
                    print(line.decode("ascii", "replace"))
        elif online:
            markers = (b"STOCK-UPDATE-PASS", b"STOCK-HARDLINK-PASS", b"STOCK-INSTALL-PASS",
                       b"STOCK-HEADLESS-PASS", b"STOCK-EDITOR-PASS")
            tests = "quarterly install and editor saves"
        else:
            markers = (b"pkgmap probe passed", b"PKG-ADD-PASS", b"PKG-REPO-PASS", b"PKG-JQ-PASS")
            tests = "pkg add, repository and jq dependency tests"
        for marker in markers:
            if marker not in lines:
                raise RuntimeError(f"Missing {marker.decode()}, see {log}")
        print(f"FreeBSD 15.2 GENERIC {args.cpu} passed {tests}")


if __name__ == "__main__":
    try:
        main()
    except (ValueError, RuntimeError, OSError, subprocess.SubprocessError) as error:
        sys.exit(str(error))
