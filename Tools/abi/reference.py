#!/usr/bin/env python3
"""Run the exact ELF probes from a SwiftBSD test image on FreeBSD 15.2 GENERIC."""
import argparse
from contextlib import contextmanager
import hashlib
import io
import lzma
import mmap
import os
from pathlib import Path
import platform
import re
import runpy
import select
import shutil
import subprocess
import sys
import tarfile
import tempfile
import time

ROOT = Path(__file__).resolve().parents[2]
BUILD = ROOT / ".build"
CACHE = BUILD / "reference"
# FreeBSD releases/<platform>/ISO-IMAGES/15.2/CHECKSUM.SHA256-FreeBSD-15.2-RELEASE-*
RELEASE = {
    "arm64": ("arm64/aarch64", "arm64-aarch64", 183,
              "b2cf42f3bc08aaa07b8f22d5c9cee644ecc031bffa47bb6f4c1ba57c6979055d",
              "9ef8e6ab29bff722f259f2e5275ce1496614af13ce13444e0b1124b6337a4864"),
    "amd64": ("amd64/amd64", "amd64", 62,
              "9a1c45725692ca3604d33378afc1c32e37ce04fccf2ccb1ad8e479b948852ebb",
              "d01ed2c48ec9498ce3af4474405d6ef8a63c5650251f2788df01bf0b499fa168"),
}


def verify(path, expected):
    h = hashlib.sha256()
    with path.open("rb") as f:
        for block in iter(lambda: f.read(1 << 20), b""):
            h.update(block)
    if h.hexdigest() != expected:
        raise ValueError(f"FreeBSD SHA-256 mismatch for {path}")


def media(cpu, fetch, work):
    directory, name, _, archive_sha, disk_sha = RELEASE[cpu]
    disk = CACHE / f"FreeBSD-15.2-RELEASE-{name}-mini-memstick.img"
    if not disk.exists():
        archive = disk.with_suffix(".img.xz")
        if not archive.exists():
            if not fetch:
                raise ValueError(f"Missing {archive}. Pass --fetch to download the pinned media.")
            url = f"https://download.freebsd.org/releases/{directory}/ISO-IMAGES/15.2/{archive.name}"
            temp = work / "release.xz"
            subprocess.run(["curl", "-fSL", "--proto", "=https", "--retry", "3", "-o", temp, url],
                           check=True)
            verify(temp, archive_sha)
            temp.replace(archive)
        verify(archive, archive_sha)
        temp = work / "release.img"
        with lzma.open(archive, "rb") as source, temp.open("wb") as dest:
            shutil.copyfileobj(source, dest, 1 << 20)
        verify(temp, disk_sha)
        temp.replace(disk)
    else:
        verify(disk, disk_sha)
    return disk


def programs(image, cpu, *, include=()):
    # Use bytes already linked for the Swift guest, not a second compilation.
    base = runpy.run_path(str(ROOT / "Tools/pack-base.py"))
    header, entry = base["HEADER"], base["ENTRY"]
    result = {}
    with image.open("rb") as f, mmap.mmap(f.fileno(), 0, access=mmap.ACCESS_READ) as data:
        magic, machine, size, count, table, strings = header.unpack_from(data)
        if (magic != b"SBF1" or machine != RELEASE[cpu][2] or size != len(data)
                or not header.size <= table < strings <= size or table + count * entry.size != strings):
            raise ValueError(f"Invalid {cpu} probe image {image}")
        for record in entry.iter_unpack(data[table:strings]):
            start, length = record[7:9]
            path = data[start:start + length]
            match = re.fullmatch(rb"/usr/bin/([A-Za-z0-9]+)-probe", path)
            if match:
                name = match[1].decode("ascii")
            elif path in include:
                name = path.decode("ascii")
            else:
                continue
            offset, length = record[10], record[12]
            if (offset + length > table or length > 4 << 20 or data[offset:offset+4] != b"\x7fELF"
                    or name in result):
                raise ValueError(f"Invalid probe {name}")
            result[name] = data[offset:offset + length]
    if not result:
        raise ValueError(f"No probes in {image}")
    return result


def select_probes(cpu, volumes, only):
    # A successful run on every ELF found in an old volume can still miss a
    # newly added test. Require the producer's current suite unless explicitly
    # testing a subset. Renamed volumes must still contain one complete suite.
    producer = runpy.run_path(str(ROOT / "Tests/threads.py"))
    suites = {key.lower() + ".img": {name for name, _ in producer[key]}
              for key in ("ABI", "THREADS", "PROCESSES", "IPC", "RCTL", "SCTP", "BIBA", "NLM", "NOSIGNAL")}
    probes = {}
    for volume in volumes:
        extra = programs(volume, cpu)
        if not only:
            expected = suites.get(volume.name)
            if expected is None and extra.keys() not in suites.values():
                raise ValueError(f"{volume} is not a complete test suite. Rebuild or pass --only.")
            if expected is not None and extra.keys() != expected:
                raise ValueError(f"Stale suite in {volume}: missing {sorted(expected - extra.keys())}, "
                                 f"unexpected {sorted(extra.keys() - expected)}. Rebuild the image.")
        duplicate = probes.keys() & extra.keys()
        if duplicate:
            raise ValueError(f"duplicate probes in {volume}: {sorted(duplicate)}")
        probes.update(extra)
    if only:
        missing = set(only) - probes.keys()
        if missing:
            raise ValueError(f"missing probes: {sorted(missing)}")
        return {name: probes[name] for name in only}
    return probes


def payload(path, probes, *, workers=0):
    # Read-only, unpartitioned tar disk. No network or shared host directories.
    script = ["#!/bin/sh", "ulimit -c 0", "cd /tmp || exit 2", "export STOCK_FREEBSD_TEST=1"]
    if "nlm" in probes:
        if len(probes) != 1:
            raise ValueError("run the NLM service separately from the no-daemon probes")
        # No NIC. The release daemons need writable /var state in this
        # single-user snapshot. All mounts are memory-backed.
        script.extend(["ifconfig lo0 127.0.0.1 up || exit 2",
                       "mount -t tmpfs tmpfs /var || exit 2",
                       "mkdir -p /var/run /var/db /var/db/statd /var/log || exit 2",
                       "/usr/sbin/rpcbind || exit 2", "sleep 1",
                       "/usr/sbin/rpc.statd || exit 2", "sleep 1"])
    if "swap" in probes:
        # Never use the installer, the test volume, or an existing disk.
        # md0 holds /tmp. Only create the new provider inside the guest.
        script.append("mdconfig -a -t malloc -s 14m -u 1 || exit 2")
    if "ksem" in probes:
        script.append("kldload -n sem")
    if "mqueue" in probes:
        script.append("kldload -n mqueuefs")
    with tarfile.open(path, mode="w", format=tarfile.USTAR_FORMAT) as archive:
        def add(name, contents):
            entry = tarfile.TarInfo(name)
            entry.size, entry.mode = len(contents), 0o755
            archive.addfile(entry, io.BytesIO(contents))
        # The no-daemon NLM probe runs before ifoff enables lo0.
        # Otherwise the stock kernel retries rpcbind for 25 s each
        # on IPv6 and IPv4 instead of getting an immediate route error.
        order = sorted(probes, key=lambda key: (key != "rpc", key))
        for name in order:
            if name == "sctp":
                # Earlier RPC tests need the original route-free guest.
                script.extend(["ifconfig lo0 127.0.0.1 up || exit 2",
                               "kldload -n sctp || exit 2", "sleep 1"])
            program = probes[name]
            binary = name + "-probe"
            add(binary, program)
            h = hashlib.sha256(program).hexdigest()
            extra = f" --threads{workers}" if workers else ""
            script += [f'test "$(sha256 -q {binary})" = {h} || exit 2',
                       f'echo "BEGIN {name} {h}"', f"timeout -f -k 2 15 /tmp/{binary}{extra}",
                       f'echo "EXIT {name} $?"']
        script += ["echo REFERENCE-DONE"]
        add("run.sh", ("\n".join(script) + "\n").encode("ascii"))


def command(cpu, qemu, firmware, disk, payload_path, accel, *, online=False, memory_mib=1536, cpus=1):
    arm = cpu == "arm64"
    if cpus not in range(1, 5):
        raise ValueError("Expected 1 to 4 virtual CPUs")
    if any("," in str(p) for p in (firmware, disk, payload_path)):
        raise ValueError("QEMU drive paths cannot contain commas")
    if accel == "auto":
        accel = ("hvf" if arm and platform.system() == "Darwin" and
                 platform.machine() == "arm64" else "tcg")
    if not arm and accel == "hvf":
        raise ValueError("Use TCG for the amd64 reference")
    network = "user,model=virtio-net-pci" if online else "none"
    argv = [qemu, "-accel", accel, "-m", f"{memory_mib:d}M", "-smp", str(cpus), "-nographic",
            "-monitor", "none", "-nic", network, "-no-reboot", "-device", "virtio-rng-pci"]
    if arm:
        argv += ["-machine", "virt,gic-version=3", "-cpu", "host" if accel == "hvf" else "max",
                 "-bios", firmware / "edk2-aarch64-code.fd"]
    else:
        argv += ["-machine", "q35", "-cpu", "max", "-vga", "none",
                 "-drive", f"if=pflash,format=raw,readonly=on,file={firmware}/edk2-x86_64-code.fd",
                 "-drive", f"if=pflash,format=raw,snapshot=on,file={firmware}/edk2-i386-vars.fd"]
    argv += ["-drive", f"file={disk},if=virtio,format=raw,snapshot=on",
             "-drive", f"file={payload_path},if=virtio,format=raw,readonly=on"]
    return argv


@contextmanager
def console(argv, log, timeout=300):
    deadline = time.monotonic() + timeout
    buf = bytearray()
    with subprocess.Popen(argv, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          stderr=subprocess.STDOUT) as guest, log.open("wb") as output:
        def until(marker, seconds=None):
            start = len(buf)
            end = min(deadline, time.monotonic() + seconds) if seconds else deadline
            while marker not in buf[start:]:
                if time.monotonic() >= end or len(buf) > 4 << 20:
                    raise RuntimeError(f"timeout or excessive output awaiting {marker!r} in {log}")
                if not select.select([guest.stdout], [], [], 1)[0]:
                    continue
                block = os.read(guest.stdout.fileno(), 8192)
                if not block:
                    raise RuntimeError(f"guest exited before {marker!r}, see {log}")
                buf.extend(block)
                output.write(block)
                output.flush()
                if b"SETUP-FAILED" in buf[start:]:
                    raise RuntimeError(f"setting up guest probes failed, see {log}")
        def send(text):
            # Strings are shell commands, bytes are raw console keystrokes.
            guest.stdin.write(text if isinstance(text, bytes) else text.encode("ascii") + b"\r")
            guest.stdin.flush()
        try:
            yield guest, buf, send, until
        finally:
            if guest.poll() is None:
                guest.kill()


def run(cpu, argv, log, *, racct=False, biba=False, volume_mib=64, timeout=300, exercise=None,
        tmpfs=False):
    with console(argv, log, timeout) as (guest, buf, send, until):
        until(b"Autoboot in")
        send(b"3" if racct or biba else b"2")
        if racct or biba:
            if racct:
                until(b"OK ")
                send("set kern.racct.enable=1")
            if biba:
                until(b"OK ")
                send("load /boot/kernel/kernel")
                until(b"OK ")
                send("load /boot/kernel/mac_biba.ko")
            until(b"OK ")
            send("boot -s")
        until(b"RETURN for /bin/sh:")
        if b"188a89823921 GENERIC " + cpu.encode() not in buf:
            raise RuntimeError(f"expected FreeBSD 15.2 RELEASE GENERIC {cpu}, see {log}")
        send("")
        until(b" # ")
        # The only newfs target is a freshly allocated, guest-only memory
        # disk. The installer stays read-only and all writes are disposable.
        send("stty -echo; uname -mrs")
        until(b"FreeBSD 15.2-RELEASE " + cpu.encode())
        size = f"{volume_mib:d}m"
        labels = "tunefs -l enable /dev/md0 && " if biba else ""
        if tmpfs:
            send(f"mount -t tmpfs -o size={size} tmpfs /tmp && echo FS-''READY || echo SETUP-''FAILED")
        else:
            send(f"mdconfig -a -t swap -s {size} -u 0 && newfs -O 2 /dev/md0 && "
                 f"{labels}mount -o acls /dev/md0 /tmp && echo FS-''READY || echo SETUP-''FAILED")
        until(b"FS-READY")
        if exercise:
            exercise(send, until)
        else:
            send("tar -xf /dev/vtbd1 -C /tmp && /bin/sh /tmp/run.sh || echo SETUP-''FAILED")
            until(b"REFERENCE-DONE")
        send("/sbin/halt -p")
        if guest.wait(timeout=25):
            raise RuntimeError(f"reference shutdown failed, see {log}")
    return bytes(buf).replace(b"\r", b"")


def results(cpu, data, probes, *, workers=0):
    failed = []
    for name, program in sorted(probes.items()):
        digest = hashlib.sha256(program).hexdigest()
        begin = f"BEGIN {name} {digest}\n".encode()
        end = f"EXIT {name} ".encode()
        lines = data.partition(begin)[2]
        output, marker, tail = lines.partition(end)
        expected = f"pthread{workers}" if workers else name
        if not marker or not tail.startswith(b"0\n") or f"{expected} probe passed".encode() not in output.splitlines():
            failed.append(name)
            print(f"{cpu} FAIL {name}  {output[-500:].decode('utf-8', 'replace').strip()}")
        else:
            print(f"{cpu} PASS {expected}")
    print(f"FreeBSD 15.2 GENERIC {cpu} passed {len(probes)-len(failed)}/{len(probes)}")
    return not failed


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("cpu", choices=RELEASE)
    parser.add_argument("--image", type=Path, help="SwiftBSD image containing compiled probes")
    parser.add_argument("--also", type=Path, action="append", default=[],
                        help="include probes from an additional SwiftBSD volume")
    parser.add_argument("--only", nargs="+", default=[], help="run just these probe names")
    stress = parser.add_mutually_exclusive_group()
    for size in (80, 256):
        stress.add_argument(f"--threads{size}", dest="workers", action="store_const", const=size,
                            help=f"exercise {size} simultaneous libthr workers")
    parser.add_argument("--biba", action="store_true", help="preload mac_biba and enable multilabel on the test volume")
    parser.add_argument("--racct", action="store_true", help="enable kern.racct.enable at boot")
    parser.add_argument("--fetch", action="store_true", help="allow verified mini-memstick download")
    parser.add_argument("--firmware", type=Path, default=os.getenv("QEMU_FIRMWARE"))
    parser.add_argument("--qemu")
    parser.add_argument("--accel", choices=("auto", "hvf", "tcg"), default="auto")
    args = parser.parse_args()
    arm = args.cpu == "arm64"
    qemu = shutil.which(args.qemu or ("qemu-system-aarch64" if arm else "qemu-system-x86_64"))
    if not qemu:
        parser.error("Install the matching QEMU emulator")
    firmware = args.firmware or Path(qemu).resolve().parents[1] / "share/qemu"
    default = "biba.img" if args.biba else "rctl.img" if args.racct else "abi.img"
    if args.workers:
        default = "threads.img"
    image = args.image or (BUILD if arm else BUILD / "x86_64") / default
    probes = select_probes(args.cpu, [image, *args.also], args.only)
    if args.workers and set(probes) != {"pthread"}:
        parser.error(f"--threads{args.workers} needs just the pthread probe")
    if args.only:
        print(f"Explicit reference subset: {', '.join(sorted(probes))}", flush=True)
    CACHE.mkdir(exist_ok=True, parents=True)
    with tempfile.TemporaryDirectory(dir=CACHE) as workdir:
        work = Path(workdir)
        disk = media(args.cpu, args.fetch, work)
        path = work / "probes.tar"
        payload(path, probes, workers=args.workers)
        argv = command(args.cpu, qemu, firmware, disk, path, args.accel)
        log = CACHE / (args.cpu + ".log")
        print(f"Booting FreeBSD {args.cpu} with {len(probes)} probes, log {log}", flush=True)
        data = run(args.cpu, argv, log, racct=args.racct, biba=args.biba)
        return 0 if results(args.cpu, data, probes, workers=args.workers) else 1


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (ValueError, RuntimeError, OSError, subprocess.SubprocessError) as error:
        sys.exit(str(error))
