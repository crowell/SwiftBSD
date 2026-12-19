#!/usr/bin/env python3
"""Install the real quarterly D-Bus package and check its account after a cold boot.

python3 -B Tests/installed_dbus.py --arch amd64 --fs ufs --fetch disk.raw
python3 -B Tests/installed_dbus.py --arch arm64 --fs ufs --accel hvf disk.raw
python3 -B Tests/installed_dbus.py --arch arm64 --fs ufs --stock disk.raw

Use a clean native console disk. Both the FreeBSD staging helper and SwiftBSD
run with no NIC and only receive a disposable disk copy. --fetch allows the
host to populate missing signed-catalogue packages and reference media.
--stock runs the identical install inside a stock FreeBSD chroot for comparison.
"""
import argparse
import io
import os
from pathlib import Path
import platform
import re
import select
import subprocess
import sys
import tarfile
import tempfile
import time

from installed_root import ROOT, boot, installer
from upgrade_console import UFS_CHECK, ZFS_MOUNT, ZFS_FINISH

sys.path.insert(0, str(ROOT / "Tools/desktop"))
import quarterly
import repository

CACHE = ROOT / ".build/dbus-pw"
STAGE = r"""
set -eu
@MOUNT@
cd /mnt
test "$(cat etc/hostname)" = swiftbsd-native
test -d root && test ! -L root || exit 1
mkdir root/dbus-test
cd root/dbus-test
cp /tmp/*.pkg /tmp/meta.conf /tmp/test.sh .
tar -xOf pkg.pkg '*/sbin/pkg-static' > pkg-static
chmod 755 pkg-static
mkdir repos
echo 'Local: { url: "file:///root/dbus-test", enabled: true }' > repos/Local.conf
cd /
@COMPARE@
sync
@UNMOUNT@
echo DBUS-STAGED
echo REFERENCE-DONE
"""

COMPARE = r"""
test -d /mnt/dev && test ! -L /mnt/dev || exit 1
mount -t devfs devfs /mnt/dev
chroot /mnt /bin/sh /root/dbus-test/test.sh install
umount /mnt/dev
"""

GUEST = r"""
set -eu
cd /root/dbus-test
pkg() { /usr/local/sbin/pkg -R /root/dbus-test/repos "$@"; }
if [ "$1" = install ]; then
    if pw groupshow messagebus >/dev/null 2>&1 || pw usershow messagebus >/dev/null 2>&1; then
        echo 'Expected a clean disk without the messagebus account'
        exit 1
    fi
    ./pkg-static -R /root/dbus-test/repos add /root/dbus-test/pkg.pkg
    pkg install -y dbus
fi
pkg info -e dbus
pkg check -d -a
pkg check -s -a
id messagebus
pw groupshow messagebus
pw usershow messagebus
test "$(id -u messagebus)" = 556
test "$(id -g messagebus)" = 556
test "$(stat -f %u:%g:%p /etc/master.passwd)" = 0:0:100600
test "$(stat -f %u:%g:%p /etc/spwd.db)" = 0:0:100600
/usr/local/bin/dbus-daemon --version
sync
echo "DBUS-PASS-$1"
"""


def fetch(abi, name, row, online):
    """Reuse the pkg and desktop caches, with a separate cache for missing dependencies."""
    directory = CACHE / abi
    leaf = name + ".pkg"
    cached = [ROOT / ".build" / cache / abi / leaf for cache in ("pkg", "xfce")]
    path = next((p for p in cached if p.exists()), directory / leaf)
    limit = row["pkgsize"] if row else 32 << 20
    remote = row["path"] if row else leaf
    url = f"https://pkg.FreeBSD.org/FreeBSD:15:{abi}/quarterly/{remote}"
    with repository.cached(path, url, limit, not online) as stream:
        if row is None:
            return repository.signed_index(stream, directory)
        # The verified bytes themselves enter the staging archive.
        content = stream.read(limit + 1)
        repository.verify(io.BytesIO(content), row)
        return content


def payload(args, work):
    abi = "amd64" if args.arch == "amd64" else "aarch64"
    (CACHE / abi).mkdir(parents=True, exist_ok=True)
    data, digest = fetch(abi, "packagesite", None, args.fetch)
    rows = repository.closure(repository.packages(data, abi), ["pkg", "dbus"], False)
    print(f"{abi} signed quarterly catalogue {digest}, dbus {rows['dbus']['version']}", flush=True)
    if args.fs == "ufs":
        options = "nosuid" if args.stock else "nosuid,noexec"
        mount = UFS_CHECK + f"mount -o {options} /dev/vtbd2p2 /mnt"
        unmount = "umount /mnt\n" + UFS_CHECK
    else:
        mount, unmount = ZFS_MOUNT, ZFS_FINISH
    script = STAGE.replace("@MOUNT@", mount).replace("@UNMOUNT@", unmount)
    script = script.replace("@COMPARE@", COMPARE if args.stock else "")
    path = work / "packages.tar"
    with tarfile.open(path, "x") as archive:
        installer.add(archive, "run.sh", script.encode())
        installer.add(archive, "test.sh", GUEST.encode())
        local = []
        for name, row in rows.items():
            repository.check_row(name, row)
            leaf = name + ".pkg"
            installer.add(archive, leaf, fetch(abi, name, row, args.fetch))
            local.append(dict(row, path=leaf, repopath=leaf))
        for leaf, contents in quarterly.metadata(local).items():
            installer.add(archive, leaf, contents)
    return path


def stage(args, work, disk, log):
    ref = installer.reference
    cpu = args.arch if args.stock else args.helper_arch
    qemu, firmware, accel = boot.runtime(cpu, firmware=os.getenv("QEMU_FIRMWARE"),
                                        accel=args.accel if args.stock else None)
    ref.CACHE.mkdir(parents=True, exist_ok=True)
    media = ref.media(cpu, args.fetch, work)
    cmd = ref.command(cpu, qemu, firmware, media, payload(args, work), accel, memory_mib=3072)
    cmd += ["-drive", f"file={disk},if=virtio,format=raw"]
    print(f"FreeBSD {cpu} log {log}", flush=True)
    output = ref.run(cpu, cmd, log, volume_mib=160, timeout=420)
    if b"DBUS-STAGED" not in output.splitlines():
        raise RuntimeError(f"FreeBSD staging failed, see {log}")
    if args.stock:
        verify(output, "install")


def verify(output, phase):
    if phase == "install" and not all(marker in output for marker in
                                      (b"Creating group 'messagebus'", b"Creating user 'messagebus'")):
        raise RuntimeError("The D-Bus pre-install script did not create the service account")
    if (f"DBUS-PASS-{phase}".encode() not in output.splitlines() or
            b"D-Bus Message Bus Daemon " not in output or
            b"uid=556(messagebus) gid=556(messagebus)" not in output or
            re.search(rb"(?m)^(pkg:|pkg-static:|Cannot install |pw:|ldconfig:)", output.replace(b"\r", b"\n"))):
        raise RuntimeError(f"D-Bus account or package check failed in {phase}")


def exercise(argv, args, phase):
    prompt = b"root@swiftbsd:~ # "
    start = time.monotonic()
    with subprocess.Popen(argv, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          stderr=subprocess.STDOUT) as guest:
        def expect(marker):
            output = bytearray()
            while marker not in output:
                if time.monotonic() - start > 600 or len(output) > 4 << 20 or b"FAIL " in output:
                    raise RuntimeError(f"Failed to reach {marker!r} in {phase}")
                if not select.select([guest.stdout], [], [], 1)[0]:
                    continue
                chunk = os.read(guest.stdout.fileno(), 8192)
                if not chunk:
                    raise RuntimeError(f"Unexpected exit before {marker!r}")
                sys.stdout.buffer.write(chunk)
                sys.stdout.buffer.flush()
                output.extend(chunk)
            return bytes(output)

        def send(line):
            guest.stdin.write(line.encode() + b"\r")
            guest.stdin.flush()

        try:
            banner = expect(b"login: ")
            machine = b"ARM64" if args.arch == "arm64" else b"x86_64"
            if (b"SwiftBSD | " + machine + b" |" not in banner or
                    f" on / ({args.fs}, read/write)".encode() not in banner):
                raise RuntimeError("Missing SwiftBSD or writable root boot marker")
            send("root")
            expect(prompt)
            send(f"/bin/sh /root/dbus-test/test.sh {phase}")
            result = expect(prompt)
            send("/sbin/reboot -pq")
            expect(b"System halted")
            if guest.wait(timeout=20):
                raise RuntimeError("SwiftBSD shutdown failed")
            verify(result, phase)
        finally:
            if guest.poll() is None:
                guest.kill()
    print(f"{phase} took {time.monotonic() - start:.1f}s", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--arch", choices=("arm64", "amd64"), required=True)
    parser.add_argument("--fs", choices=("ufs", "zfs"), required=True)
    parser.add_argument("--accel", choices=("hvf", "tcg"))
    parser.add_argument("--controller", choices=("virtio", "ahci", "nvme"), default="virtio")
    parser.add_argument("--helper-arch", choices=("arm64", "amd64"),
                        default="arm64" if platform.machine() in ("arm64", "aarch64") else "amd64")
    parser.add_argument("--fetch", action="store_true")
    parser.add_argument("--stock", action="store_true", help="run the install under FreeBSD GENERIC")
    parser.add_argument("image", type=Path)
    args = parser.parse_args()
    source = boot.source(args.image)
    boot.standalone(source, "raw")
    CACHE.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=CACHE) as tmp:
        work = Path(tmp)
        disk = work / "installed.raw"
        original = boot.stage(source, disk)
        boot.standalone(disk, "raw")
        stage(args, work, disk, CACHE / f"{work.name}-stage.log")
        if not args.stock:
            qemu, firmware, accel = boot.runtime(args.arch, firmware=os.getenv("QEMU_FIRMWARE"), accel=args.accel)
            argv = boot.boot_command(args.arch, qemu, firmware, disk, accel, writable=True, controller=args.controller)
            for phase in ("install", "cold"):
                exercise(argv, args, phase)
        if boot.fingerprint(source.stat()) != original:
            raise RuntimeError("Input disk changed during the test")
    checks = "FreeBSD chroot install" if args.stock else "SwiftBSD install and cold-boot account checks"
    print(f"PASS {args.arch} {args.fs} offline D-Bus {checks}")


if __name__ == "__main__":
    try:
        main()
    except (ValueError, RuntimeError, OSError, subprocess.SubprocessError) as exc:
        sys.exit(str(exc))
