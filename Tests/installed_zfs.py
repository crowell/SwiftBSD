#!/usr/bin/env python3
"""Test a disposable installed ZFS root through a VM crash, reboot and OpenZFS replay.

python3 -B Tests/installed_zfs.py --arch arm64 --accel hvf disk.raw
python3 -B Tests/installed_zfs.py --arch amd64 --mib 8 disk.raw

QEMU runs offline and receives only private copies of a powered-off console
disk. Kill the first guest after fsync. Check one copy immediately in stock
FreeBSD and the other after a SwiftBSD cold boot and further mutations.
Times include guest utilities, serial round trips and host storage.
"""
import argparse
import hashlib
import os
from pathlib import Path
import select
import subprocess
import sys
import tarfile
import tempfile
import time

from installed_root import ROOT, SCRUB, ZFS, boot, installer


DIRECTORY = "/root/zfs-recovery"
PATCH = b"updated-block"
OFFSET = 65530
PROMPT = b"root@swiftbsd:~ # "


def digest(mib, second):
    # Match the guest's nonzero data, unaligned overwrite across 64 KiB
    # and, after reboot, truncation and append. Never trust a guest digest
    # as the expected value for the other implementation.
    data = hashlib.sha256()
    unit = b"A" * (1 << 20)
    data.update(unit[:OFFSET])
    data.update(PATCH)
    if second:
        data.update(unit[OFFSET + len(PATCH):131071])
        data.update(b"cold\n")
    else:
        data.update(unit[OFFSET + len(PATCH):])
        for _ in range(mib - 1):
            data.update(unit)
    return data.hexdigest()


def original_digest(mib):
    data = hashlib.sha256()
    unit = b"A" * (1 << 20)
    for _ in range(mib):
        data.update(unit)
    return data.hexdigest()


def copy_disk(source, dest):
    if sys.platform == "darwin":
        subprocess.run(["cp", "-c", source, dest], check=True)
    else:
        boot.stage(source, dest)
    if dest.is_symlink() or not dest.is_file() or dest.samefile(source):
        raise ValueError("Expected a separate regular disk copy")
    dest.chmod(0o600)


def check_data(mib, second):
    return f'test "$(sha256 -q payload)" = {digest(mib, second)}'


def check_names(second):
    return (f'test "$(cat generation)" = {"second" if second else "first"}; '
            'test ! -e draft; test ! -e removed; '
            'i=0; while [ "$i" -lt 32 ]; do '
            f'if [ "$i" -lt {24 if second else 16} ]; then test ! -e "file-$i"; '
            'else test "$(cat file-$i)" = "record-$i"; fi; i=$((i+1)); done')


def exercise(cmd, log, mib, *, cold, rotation, endurance):
    started = time.monotonic()
    with log.open("xb") as output, subprocess.Popen(
            cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.STDOUT) as vm:
        def wait(marker, timeout=180):
            data = bytearray()
            deadline = time.monotonic() + timeout
            while marker not in data:
                left = deadline - time.monotonic()
                if left <= 0 or not select.select([vm.stdout], [], [], left)[0]:
                    raise TimeoutError(f"Waiting for {marker!r}, see {log}")
                chunk = os.read(vm.stdout.fileno(), 8192)
                if not chunk:
                    raise RuntimeError(f"Guest exited before {marker!r}, see {log}")
                output.write(chunk)
                output.flush()
                data.extend(chunk)
                if len(data) > 1 << 20 or b"FAIL " in data:
                    raise RuntimeError(f"Excess output or kernel failure, see {log}")
            return data

        def send(line):
            vm.stdin.write(line.encode("ascii") + b"\r")
            vm.stdin.flush()

        def run(label, script, *, create=False, transfer=False):
            before = time.monotonic()
            mkdir = f"mkdir {DIRECTORY}; " if create else ""
            send(f"(set -e; {mkdir}cd {DIRECTORY}; {script}); echo ZFS-RESULT-$?")
            data = wait(PROMPT, 600)
            if b"ZFS-RESULT-0" not in data.splitlines():
                raise RuntimeError(f"{label} failed, see {log}")
            seconds = time.monotonic() - before
            rate = f" ({mib / seconds:.2f} MiB/s)" if transfer else ""
            print(f"{label} {seconds:.3f}s{rate}", flush=True)
            return data

        try:
            banner = wait(b"login: ")
            if (b"SwiftBSD |" not in banner or
                    b"Mounted zroot/ROOT/default on / (zfs, read/write)" not in banner):
                raise RuntimeError(f"Expected a writable installed ZFS root, see {log}")
            send("root")
            wait(PROMPT)
            print(f"{'Cold' if cold else 'Initial'} login {time.monotonic() - started:.3f}s", flush=True)
            if cold:
                run("Cold read and SHA256", check_data(mib, False), transfer=True)
                run("Cold directory check", check_names(False))
                run("Truncate, append, delete and replace",
                    "truncate -s 131071 payload; echo cold >> payload; "
                    "i=16; while [ $i -lt 24 ]; do rm file-$i; i=$((i+1)); done; "
                    "echo second > draft; mv -f draft generation; fsync payload; fsync generation")
                run("Final verification", check_data(mib, True) + "; " + check_names(True))
                send("/sbin/reboot -pq")
                wait(b"System halted")
                if vm.wait(timeout=20):
                    raise RuntimeError(f"Guest shutdown failed, see {log}")
            else:
                # Keep the CPU and pipe overhead of generating nonzero
                # input out of the sequential write measurement.
                run(f"Prepare {mib} MiB in tmpfs",
                    "mkdir /tmp/zfs-bench; cd /tmp/zfs-bench; "
                    f"dd if=/dev/zero bs=65536 count={mib * 16} | tr '\\000' A > source; "
                    f'test "$(stat -f %z source)" = {mib << 20}', create=True)
                run("Write and fsync", "dd if=/tmp/zfs-bench/source of=payload bs=65536; fsync payload",
                    transfer=True)
                run("Create 32 files, unlink 16 and rename",
                    "i=0; while [ $i -lt 32 ]; do echo record-$i > file-$i; i=$((i+1)); done; "
                    "i=0; while [ $i -lt 16 ]; do rm file-$i; i=$((i+1)); done; "
                    "echo old > removed; rm removed; echo old > generation; "
                    "echo first > draft; mv -f draft generation; sync")
                if rotation:
                    if endurance:
                        # Each pass writes and then truncates 256 MiB of
                        # nonzero data. 32 passes exceed the full original
                        # 1,048,575 record budget even at maximum packing.
                        for i in range(32):
                            script = (f"i=0; while [ $i -lt {256 // mib} ]; do "
                                      "cat /tmp/zfs-bench/source >> scratch; i=$((i+1)); done; "
                                      'fsync scratch; test "$(stat -f %z scratch)" = 268435456; '
                                      "truncate -s 0 scratch; sync")
                            result = run(f"Recycle {(i + 1) * 256} MiB cumulative", script)
                            if b"ZFS test rotation reclaimed " not in result:
                                raise RuntimeError(f"No rotation confirmed, see {log}")
                        run("Check reclaimed scratch", "test ! -s scratch; rm scratch")
                    for attempt in range(2):
                        result = run(f"Reclaim overwritten data, pass {attempt + 1}",
                                     "dd if=/tmp/zfs-bench/source of=payload bs=65536; fsync payload; sync")
                        if b"ZFS test rotation reclaimed " not in result:
                            raise RuntimeError(f"No rotation confirmed, see {log}")
                        run("Check live payload", f'test "$(sha256 -q payload)" = {original_digest(mib)}')
                run("Overwrite and fsync",
                    f"printf {PATCH.decode()} | dd bs=1 seek={OFFSET} of=payload conv=notrunc; "
                    "fsync payload")
                # No orderly shutdown or guest sync after the final fsync.
                vm.kill()
                vm.wait(timeout=20)
        finally:
            if vm.poll() is None:
                vm.kill()


def verify(args, work, disk, log, runtime, media, *, second):
    script = ("set -eu\n" + ZFS + f"cd /mnt{DIRECTORY}\n" + check_data(args.mib, second)
              + "\n" + check_names(second) + "\ncd /\necho CONTENTS-MATCH\n"
              + SCRUB + "zdb -e -bc zroot\necho REFERENCE-DONE\n")
    payload = work / ("final.tar" if second else "crash.tar")
    with tarfile.open(payload, "x") as archive:
        installer.add(archive, "run.sh", script.encode("ascii"))
    qemu, firmware, accel = runtime
    cmd = installer.reference.command(args.arch, qemu, firmware, media, payload, accel, memory_mib=3072)
    cmd += ["-drive", f"file={disk},format=raw,if=virtio"]
    data = installer.reference.run(args.arch, cmd, log, timeout=600)
    if b"CONTENTS-MATCH" not in data.splitlines():
        raise RuntimeError(f"Missing OpenZFS content check, see {log}")
    if b"No leaks (block sum matches space maps exactly)" not in data:
        raise RuntimeError(f"ZFS space map verification failed, see {log}")
    print(f"PASS stock FreeBSD {args.arch} import, contents, scrub and space maps after "
          f"{'reboot' if second else 'crash'}", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--arch", choices=("arm64", "amd64"), required=True)
    parser.add_argument("--accel", choices=("tcg", "hvf"))
    parser.add_argument("--mib", type=int, default=8, help="initial payload size in MiB (1 through 256)")
    parser.add_argument("--endurance", action="store_true",
                        help="exercise 8 GiB of cumulative writes with --rotation on scratch media")
    parser.add_argument("--rotation", action="store_true",
                        help="require the experimental ZFS_ROTATION_TESTS kernel on a disposable image")
    parser.add_argument("--fetch", action="store_true", help="allow verified FreeBSD media download")
    parser.add_argument("image", type=Path)
    args = parser.parse_args()
    if not 1 <= args.mib <= 256:
        parser.error("--mib must be between 1 and 256")
    if args.endurance and (not args.rotation or 256 % args.mib):
        parser.error("--endurance needs --rotation and --mib evenly dividing 256")
    image = boot.source(args.image)
    if boot.disk_format(image) != "raw":
        parser.error("Expected a raw GPT disk from bsdinstall")
    original = boot.fingerprint(image.stat())
    runtime = boot.runtime(args.arch, firmware=os.getenv("QEMU_FIRMWARE"), accel=args.accel)
    cache = installer.reference.CACHE
    cache.mkdir(parents=True, exist_ok=True)
    logs = Path(tempfile.mkdtemp(prefix=f"installed-zfs-{args.arch}-", dir=ROOT / ".build"))
    print(f"Installed ZFS logs in {logs}", flush=True)
    with tempfile.TemporaryDirectory(dir=cache) as directory:
        work = Path(directory)
        media = installer.reference.media(args.arch, args.fetch, work)
        disk, crash = work / "installed.raw", work / "crash.raw"
        copy_disk(image, disk)
        qemu, firmware, accel = runtime
        cmd = boot.boot_command(args.arch, qemu, firmware, disk, accel, writable=True)
        exercise(cmd, logs / "write.log", args.mib, cold=False, rotation=args.rotation,
                 endurance=args.endurance)
        copy_disk(disk, crash)
        exercise(cmd, logs / "cold.log", args.mib, cold=True, rotation=args.rotation,
                 endurance=args.endurance)
        verify(args, work, crash, logs / "crash-stock.log", runtime, media, second=False)
        verify(args, work, disk, logs / "cold-stock.log", runtime, media, second=True)
    if boot.fingerprint(image.stat()) != original:
        raise RuntimeError("The source image changed during the test")


if __name__ == "__main__":
    try:
        main()
    except (ValueError, OSError, RuntimeError, subprocess.SubprocessError) as error:
        sys.exit(str(error))
