#!/usr/bin/env python3
"""Run stock FreeBSD htop in a powered-off SwiftBSD console image.

python3 -B Tests/installed_htop.py --arch arm64 --accel hvf installed.raw
python3 -B Tests/installed_htop.py --arch amd64 --cpus 2 installed.qcow2
python3 -B Tests/installed_htop.py --arch arm64 --stage --fetch console.raw

The default tests an installed pkg and htop on a standalone image. For a
raw UFS console with pkg but no htop, --stage gives a private disk copy
the signed quarterly packages. --fetch permits missing package and helper
media downloads on the host. No guest has network access. Installation,
configuration and runtime writes are discarded. X stays stopped.
"""
import argparse
from graphlib import TopologicalSorter
import os
from pathlib import Path
import platform
import re
import subprocess
import sys
import tarfile
import tempfile

import installed_dbus as packages
from installed_root import ROOT, boot, installer


STAGE = f"""set -eu
{packages.UFS_CHECK}
mount -o nosuid,noexec /dev/vtbd2p2 /mnt
cd /mnt
test -d root && test ! -L root || exit 1
test -f usr/local/sbin/pkg
mkdir root/htop-regression
cp /tmp/*.pkg root/htop-regression/
cd /
sync
umount /mnt
{packages.UFS_CHECK}
echo HTOP-STAGED
echo REFERENCE-DONE
"""


def stage(args, work, disk, log):
    abi = "aarch64" if args.arch == "arm64" else "amd64"
    (packages.CACHE / abi).mkdir(parents=True, exist_ok=True)
    data, digest = packages.fetch(abi, "packagesite", None, args.fetch)
    rows = packages.repository.closure(packages.repository.packages(data, abi), ["htop"], False)
    for name, row in rows.items():
        packages.repository.check_row(name, row)
    if sum(row["pkgsize"] for row in rows.values()) > 96 << 20:
        raise ValueError("Package selection too large for the staging memory disk")
    order = TopologicalSorter({name: row.get("deps", {}) for name, row in rows.items()})
    bundle = work / "packages.tar"
    print(f"{abi} signed quarterly catalogue {digest}, htop {rows['htop']['version']}", flush=True)
    with tarfile.open(bundle, "x") as archive:
        installer.add(archive, "run.sh", STAGE.encode("ascii"))
        for name, row in rows.items():
            installer.add(archive, name + ".pkg", packages.fetch(abi, name, row, args.fetch))
    ref = installer.reference
    ref.CACHE.mkdir(parents=True, exist_ok=True)
    cpu = args.helper_arch
    qemu, firmware, accel = boot.runtime(cpu, firmware=os.getenv("QEMU_FIRMWARE"))
    argv = ref.command(cpu, qemu, firmware, ref.media(cpu, args.fetch, work), bundle, accel,
                       memory_mib=3072)
    argv += ["-drive", f"file={disk},if=virtio,format=raw"]
    data = ref.run(cpu, argv, log, volume_mib=128, timeout=600)
    if b"HTOP-STAGED" not in data.splitlines():
        raise RuntimeError(f"FreeBSD staging failed, see {log}")
    return list(order.static_order())


def exercise(argv, log, staged):
    with installer.reference.console(argv, log, timeout=900) as (guest, buf, send, until):
        def run(command):
            start = len(buf)
            send(command + " && echo HTOP-''OK || echo SETUP-''FAILED")
            until(b"HTOP-OK", 180)
            return bytes(buf[start:])

        until(b"login: ", 420)
        send("root")
        until(b"root@swiftbsd:~ # ", 30)
        run("stty -echo rows 30 cols 120 && export TERM=xterm")
        for name in staged:
            run(f"(pkg info -e {name} || pkg add /root/htop-regression/{name}.pkg)")
        run("pkg info -e htop && /usr/local/bin/htop --version")
        output = run("/usr/local/bin/htop -C -d 10 -n 2")
        # hw.pagesize alone does not satisfy htop's FreeBSD backend.
        run('test "$(sysctl -n vm.stats.vm.v_page_size)" = 4096')
        fields = (b"Tasks:", b"PID", b"CPU%", b"Command", b"init", b"F10", b"Quit")
        if not all(key in output for key in fields) or not re.search(rb"\d+\.\d+ htop\b", output):
            raise RuntimeError(f"Missing htop headers or process rows, see {log}")
        send("/sbin/reboot -pq")
        until(b"System halted", 60)
        if guest.wait(timeout=20):
            raise RuntimeError(f"QEMU shutdown failed, see {log}")


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--arch", choices=("arm64", "amd64"), required=True)
    parser.add_argument("--accel", choices=("hvf", "tcg"))
    parser.add_argument("--cpus", type=int, choices=boot.CPU_COUNTS, default=2)
    parser.add_argument("--stage", action="store_true")
    parser.add_argument("--fetch", action="store_true")
    parser.add_argument("--helper-arch", choices=("arm64", "amd64"),
                        default="arm64" if platform.machine() in ("arm64", "aarch64") else "amd64")
    parser.add_argument("image", type=Path)
    args = parser.parse_args()
    if args.fetch and not args.stage:
        parser.error("--fetch requires --stage")
    image = boot.source(args.image)
    boot.standalone(image, "raw" if args.stage else boot.disk_format(image))
    original = boot.fingerprint(image.stat())
    cache = ROOT / ".build/installed-htop"
    cache.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=cache) as tmp:
        work = Path(tmp)
        disk = image
        staged = []
        if args.stage:
            disk = work / "disk.raw"
            boot.stage(image, disk)
            boot.standalone(disk, "raw")
            staged = stage(args, work, disk, cache / f"{work.name}-stage.log")
        qemu, firmware, accel = boot.runtime(args.arch, firmware=os.getenv("QEMU_FIRMWARE"), accel=args.accel)
        argv = boot.boot_command(args.arch, qemu, firmware, disk, accel, writable=True, cpus=args.cpus)
        log = cache / f"{work.name}-{args.arch}.log"
        print(f"SwiftBSD {args.arch} log {log}", flush=True)
        exercise(argv + ["-snapshot"], log, staged)
    if boot.fingerprint(image.stat()) != original:
        raise RuntimeError("The source disk changed while testing")
    print(f"PASS {args.arch} guest htop process display and exit")


if __name__ == "__main__":
    try:
        main()
    except (ValueError, OSError, RuntimeError, subprocess.SubprocessError) as error:
        sys.exit(str(error))
