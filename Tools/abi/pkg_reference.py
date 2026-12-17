#!/usr/bin/env python3
"""Exercise verified FreeBSD packages in an offline, disposable GENERIC guest."""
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


def payload(path, cpu):
    abi = "aarch64" if cpu == "arm64" else "amd64"
    sources = packages.verified(abi, PROGRAMS, fetch=False)
    script = ["#!/bin/sh", "set -eu", "ulimit -c 0", "cd /tmp"]
    with tarfile.open(path, mode="w", format=tarfile.USTAR_FORMAT) as archive:
        def add(name, data):
            entry = tarfile.TarInfo(name)
            entry.size, entry.mode = len(data), 0o644
            archive.addfile(entry, io.BytesIO(data))

        # The same executable runs from the SwiftBSD package image.
        add("pkgmap", (packages.cache(abi) / "pkgmap").read_bytes())
        script.extend(["chmod 755 pkgmap", "./pkgmap"])
        # Include the complete authenticated closure, including jq's dependency.
        for name, source in sources.items():
            data = source.read_bytes()
            add(name + ".pkg", data)
            script.append(f'test "$(sha256 -q {name}.pkg)" = {hashlib.sha256(data).hexdigest()}')
        sample = io.BytesIO()
        with zipfile.ZipFile(sample, "w") as fixture:
            fixture.writestr(zipfile.ZipInfo("sample.txt"), b"swiftbsd", zipfile.ZIP_DEFLATED)
        add("sample.zip", sample.getvalue())
        add("run.sh", ("\n".join(script) + "\n" + GUEST).encode("ascii"))


def main():
    parser = argparse.ArgumentParser(description=__doc__,
                                     epilog="Requires cached reference media and signed pkg inputs. No downloads.")
    parser.add_argument("cpu", choices=reference.RELEASE)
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
        payload(path, args.cpu)
        argv = reference.command(args.cpu, qemu, firmware, disk, path, args.accel)
        log = reference.CACHE / ("pkg-" + args.cpu + ".log")
        print(f"Booting FreeBSD {args.cpu} for offline pkg tests, log {log}", flush=True)
        output = reference.run(args.cpu, argv, log)
        lines = output.splitlines()
        # pkg may exit successfully even if a script failed to run.
        if any(message in output for message in (b"pkg:", b"pkg-static:", b"ldconfig:")):
            raise RuntimeError(f"Unexpected pkg diagnostic, see {log}")
        for marker in (b"pkgmap probe passed", b"PKG-ADD-PASS", b"PKG-REPO-PASS", b"PKG-JQ-PASS"):
            if marker not in lines:
                raise RuntimeError(f"Missing {marker.decode()}, see {log}")
        print(f"FreeBSD 15.2 GENERIC {args.cpu} passed pkg add, repository and jq dependency tests")


if __name__ == "__main__":
    try:
        main()
    except (ValueError, RuntimeError, OSError, subprocess.SubprocessError) as error:
        sys.exit(str(error))
