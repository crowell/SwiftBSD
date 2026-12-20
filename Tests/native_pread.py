#!/usr/bin/env python3
"""Paired native I/O and VM probes on a private installed disk.

The source disk is never attached to QEMU. Stock FreeBSD prepares a copy,
SwiftBSD runs the same executable on its native root, then FreeBSD checks it.
"""
import argparse
import json
import os
from pathlib import Path
import re
import secrets
import select
import shutil
import statistics
import subprocess
import sys
import tarfile
import tempfile
import time

from installed_root import ROOT, SCRUB, UFS, ZFS, boot, installer


def build(args, work):
    base, _ = installer.base_archive(args.arch, args.fetch)
    cpu = "aarch64" if args.arch == "arm64" else "x86_64"
    subprocess.run(["tar", "-xJf", base, "-C", work,
                    "./usr/include", "./usr/lib", "./lib", "./libexec"], check=True)
    program = work / "probe"
    flags = ["-DALLOW_SERIAL_BASELINE"] if args.allow_serial_baseline else []
    if args.probe_mode == "smp":
        flags.append(f"-DSMP_SAMPLES={args.samples}")
    subprocess.run([args.clang, f"--target={cpu}-unknown-freebsd15.2",
                    f"--sysroot={work}", "-fuse-ld=lld", "-Wall", "-Werror", "-O2",
                    "-fPIE", "-pie", *flags, args.probe_source,
                    "-o", program], check=True)
    return program.read_bytes()


def reference(args, work, media, runtime, token, *, prepare, benchmark=False):
    packages = args.probe_mode == "pkg"
    folder = f"/mnt/root/native-pread-{token}"
    setup = UFS if args.fs == "ufs" else ZFS
    if prepare or benchmark:
        setup = setup.replace("mount -o ro ", "mount -o rw ")
    script = "set -eu\n" + setup
    if prepare:
        script += (f"mkdir {folder}\ncp /tmp/probe {folder}/probe\n"
                   f"chmod 755 {folder}/probe\n")
        if packages:
            script += f"cp /tmp/*.pkg /tmp/pkg-static {folder}/\nchmod 755 {folder}/pkg-static\n"
        else:
            script += f"(cd {folder} && ./probe)\n"
        if args.pkg_archive:
            script += (f"cp /tmp/pkg.pkg {folder}/pkg.pkg\n"
                       f"cp /tmp/pkg-static {folder}/pkg-static\n"
                       f"chmod 755 {folder}/pkg-static\n")
        if args.app:
            script += ("cp /tmp/loader /mnt/boot/loader.efi\n"
                       "cmp /tmp/loader /mnt/boot/loader.efi\n")
    else:
        script += f"test -x {folder}/probe\n"
        if packages:
            mode = "" if benchmark else " verify"
            script += ("mount -t devfs devfs /mnt/dev\n"
                       f"chroot /mnt /bin/sh -c 'cd /root/native-pread-{token} && "
                       f"./probe{mode}'\numount /mnt/dev\n")
        if args.probe_mode in ("aio-pair", "smp"):
            script += (f"chroot /mnt /bin/sh -c 'cd /root/native-pread-{token} && "
                       "./probe verify'\n")
        if args.pkg_archive:
            script += ("test -s /mnt/var/db/pkg/local.sqlite\n"
                       "mount -t devfs devfs /mnt/dev\n"
                       "chroot /mnt /usr/local/sbin/pkg-static info -e pkg\n"
                       "umount /mnt/dev\n")
    if args.fs == "ufs":
        script += "umount /mnt\n"
    elif prepare:
        if args.probe_mode == "smp" or packages:
            # The synchronous workload can leave a large OpenZFS log
            # block. Reimport and seed the same small head as bsdinstall.
            script += "zpool export zroot\n" + ZFS
            script += """tmp="$(mktemp /mnt/.swiftbsd-log.XXXXXX)"
echo renew > "$tmp"
fsync "$tmp"
rm "$tmp"
"""
        script += "zpool export zroot\n"
    else:
        script += SCRUB
    script += "echo REFERENCE-DONE\n"
    stage = "prepare" if prepare else "generic" if benchmark else "verify"
    payload = work / f"{stage}.tar"
    with tarfile.open(payload, "x") as archive:
        installer.add(archive, "run.sh", script.encode("ascii"))
        if prepare:
            installer.add(archive, "probe", build(args, work))
            if packages or args.pkg_archive:
                path = args.package_dir / "pkg.pkg" if packages else args.pkg_archive
                if packages:
                    for name in ("figlet", "oniguruma", "jq", "tree"):
                        installer.add(archive, name + ".pkg", (args.package_dir / (name + ".pkg")).read_bytes())
                pkg_static = subprocess.check_output(
                    ["tar", "-xOf", path, "/usr/local/sbin/pkg-static"],
                    stderr=subprocess.DEVNULL)
                installer.add(archive, "pkg.pkg", path.read_bytes())
                installer.add(archive, "pkg-static", pkg_static)
            if args.app:
                installer.add(archive, "loader", installer.application(args.app, args.arch))
    qemu, firmware, accel = runtime
    cmd = installer.reference.command(args.arch, qemu, firmware, media, payload,
                                      accel, memory_mib=3072, cpus=args.cpus)
    disk = work / ("generic.raw" if benchmark else "installed.raw")
    cmd += ["-drive", f"file={disk},if=virtio,format=raw"]
    log = args.logs / f"{stage}.log"
    output = installer.reference.run(args.arch, cmd, log)
    if b"REFERENCE-DONE" not in output.splitlines():
        raise RuntimeError(f"FreeBSD native probe failed: {log}")
    if packages and not prepare:
        if args.success_marker not in output:
            raise RuntimeError(f"FreeBSD package check failed: {log}")
        if benchmark:
            return report_pkg(output, "GENERIC")
    if prepare and not packages and args.success_marker not in output:
        raise RuntimeError(f"FreeBSD reference program failed: {log}")
    if args.probe_mode == "smp" and prepare:
        report_smp(output, args.cpus, "GENERIC", args.samples)
    if not prepare and args.probe_mode in ("aio-pair", "smp") and args.success_marker not in output:
        raise RuntimeError(f"FreeBSD cold disk verification failed: {log}")


def report_pkg(result, kernel):
    times = re.findall(rb"^native-pkg (\w+) us=(\d+)$", result, re.M)
    if [name for name, _ in times] != [b"grow4k", b"grow64k", b"pkg", b"apps", b"repeat4k"] or not all(
            int(t) for _, t in times):
        raise RuntimeError(f"incomplete {kernel} package timings")
    sample = {name.decode(): int(t) for name, t in times}
    # Sum within a single installation before taking the median across disks.
    sample["install"] = sample["pkg"] + sample["apps"]
    for name, t in sample.items():
        print(kernel, name, t, flush=True)
    return sample


def package_summary(samples):
    for kernel, runs in samples.items():
        for workload in runs[0]:
            values = [run[workload] for run in runs]
            print(kernel, workload, "median_us", statistics.median(values), values, flush=True)


def report_smp(result, cpus, kernel, samples):
    lines = re.findall(rb"^native-smp (\w+) workers=(\d+) us=(\d+)$", result, re.M)
    expected = [(name, n) for n in (1, 2, 4) if n <= cpus
                for name in ("protect", "map", "read", "write", "mixed")]
    if [(name.decode(), int(n)) for name, n, t in lines if int(t)] != expected * samples:
        raise RuntimeError(f"incomplete {kernel} native timings")
    if b"Native write visibility passed" not in result:
        raise RuntimeError(f"missing {kernel} native write checks")
    for workload in ("adjacent", "sync"):
        times = [int(t) for t in re.findall(rb"^native-write " + workload.encode() + rb" us=(\d+)$", result, re.M)]
        if len(times) != samples or not all(times):
            raise RuntimeError(f"incomplete {kernel} {workload} timings")
        print(kernel, workload, 1, statistics.median(times), times, flush=True)
    for i, (name, n) in enumerate(expected):
        times = [int(t) for _, _, t in lines[i::len(expected)]]
        print(kernel, name, n, statistics.median(times), *([times] if samples > 1 else []), flush=True)


def swiftbsd(args, work, runtime, token):
    qemu, firmware, accel = runtime
    cmd = boot.boot_command(args.arch, qemu, firmware, work / "installed.raw",
                            accel, writable=True, cpus=args.cpus)
    log = args.logs / "swiftbsd.log"
    data = bytearray()
    with log.open("wb") as output, subprocess.Popen(
            cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT) as guest:
        def wait(marker, start=0, timeout=180):
            deadline = time.monotonic() + timeout
            while data.find(marker, start) < 0:
                if b"read/write" in marker and b"read-only)" in data[start:]:
                    raise RuntimeError(f"SwiftBSD mounted the test root read-only: {log}")
                if time.monotonic() > deadline or len(data) > 4 << 20:
                    raise RuntimeError(f"SwiftBSD missing {marker!r}: {log}")
                if not select.select([guest.stdout], [], [], 1)[0]:
                    continue
                part = os.read(guest.stdout.fileno(), 8192)
                if not part:
                    raise RuntimeError(f"SwiftBSD exited before {marker!r}: {log}")
                data.extend(part)
                output.write(part)
                output.flush()

        def send(line, marker=b"root@swiftbsd:~ # ", timeout=180):
            start = len(data)
            guest.stdin.write(line.encode("ascii") + b"\r")
            guest.stdin.flush()
            wait(marker, start, timeout)
            return bytes(data[start:]).replace(b"\r", b"")

        try:
            wait(f"on / ({args.fs}, read/write)".encode())
            wait(b"login: ")
            send("root")
            mode = " core" if args.core_only and args.probe_mode == "pread" else ""
            if args.probe_mode == "smp":
                mode = f" swift-{args.fs}"
            label = args.probe_mode.upper().replace("-", "")
            result = send(f"(cd /root/native-pread-{token} && ./probe{mode}) && echo {label}-''OK")
            if args.success_marker not in result or f"{label}-OK".encode() not in result:
                raise RuntimeError(f"SwiftBSD native {args.probe_mode} failed: {log}")
            if args.probe_mode == "pread" and args.cpus > 1 and args.fastcall_marker not in result:
                raise RuntimeError(f"No native AP execution: {log}")
            if args.probe_mode == "smp":
                report_smp(result, args.cpus, "SwiftBSD", args.samples)
                if args.cpus > 1 and not args.allow_serial_baseline:
                    flags = re.search(rb"^native-smp overlap=(\d+)$", result, re.M)
                    if not flags:
                        raise RuntimeError("missing overlap evidence")
                    print("SwiftBSD overlap mask", int(flags[1]), flush=True)
            if args.probe_mode == "pkg":
                package_times = report_pkg(result, "SwiftBSD")
            if args.expect_pair_marker and b"UFS paired sector write committed" not in result:
                raise RuntimeError(f"UFS pair path was not executed: {log}")
            if args.pkg_archive:
                before = send("/sbin/sysctl -n kern.swiftbsd.smp_fastcalls")
                start = time.monotonic()
                result = send(f"(cd /root/native-pread-{token} && "
                              "./pkg-static add -f ./pkg.pkg) && echo PKG-''OK",
                              timeout=300)
                elapsed = time.monotonic() - start
                if b"PKG-OK" not in result:
                    raise RuntimeError(f"SwiftBSD official pkg add failed: {log}")
                after = send("/sbin/sysctl -n kern.swiftbsd.smp_fastcalls")
                print(f"PKG_ADD_SECONDS {elapsed:.3f} {args.arch} {args.fs}", flush=True)
                for label, value in (("BEFORE", before), ("AFTER", after)):
                    rows = re.findall(rb"(?m)^\s*(?:\d+\s+)*\d+\s*$", value)
                    if rows:
                        print("PKG_FASTCALLS_" + label, rows[-1].decode().strip(), flush=True)
                result = send("/usr/local/sbin/pkg-static info -e pkg && "
                              "/usr/local/sbin/pkg-static check -s pkg && echo PKG-''CHECKED",
                              timeout=180)
                if b"PKG-CHECKED" not in result:
                    raise RuntimeError(f"SwiftBSD official pkg integrity failed: {log}")
            send("/sbin/reboot -pq", b"System halted", 30)
            if guest.wait(timeout=20):
                raise RuntimeError(f"SwiftBSD shutdown failed: {log}")
        finally:
            if guest.poll() is None:
                guest.kill()
                guest.wait(timeout=20)
    print(f"SwiftBSD {args.arch} {args.fs} native {args.probe_mode} passed: {log}", flush=True)
    if args.probe_mode == "pkg":
        return package_times


def clone(source, target, *, materialize=False):
    if materialize:
        # Force a separate raw allocation for each guest. In particular
        # do not let a Darwin clone defer its first copy to a timed write.
        subprocess.run(["qemu-img", "convert", "-f", "raw", "-O", "raw",
                        source, target], check=True)
    elif sys.platform == "darwin":
        subprocess.run(["cp", "-c", source, target], check=True)
    else:
        shutil.copyfile(source, target)
    if source.samefile(target):
        raise ValueError("Expected an independent private disk")
    target.chmod(0o600)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--arch", choices=("arm64", "amd64"), required=True)
    parser.add_argument("--fs", choices=("ufs", "zfs"), required=True)
    parser.add_argument("--cpus", choices=(1, 4), type=int, default=4)
    parser.add_argument("--app", type=Path, required=True)
    parser.add_argument("--clang", type=Path, default=ROOT / ".tools/swift/usr/bin/clang")
    parser.add_argument("--probe-source", type=Path,
                        default=Path(__file__).with_name("NativePread.c"),
                        help="FreeBSD probe C source to stage on the installed root")
    parser.add_argument("--success-marker", type=str, default="Native tiny pread passed")
    parser.add_argument("--fastcall-marker", type=str,
                        default="native pread CPU1 fastcalls=")
    parser.add_argument("--accel", choices=("hvf", "tcg"))
    parser.add_argument("--fetch", action="store_true")
    parser.add_argument("--allow-serial-baseline", action="store_true")
    parser.add_argument("--samples", type=int, choices=(1, 3, 5), default=1,
                        help="repeat the SMP workload or the package probe (fresh clones for each install)")
    parser.add_argument("--materialize", action="store_true",
                        help="copy each prepared package disk with qemu-img instead of cloning it")
    parser.add_argument("--core-only", action="store_true",
                        help="run AP/copyout checks before the known open-target rename gap")
    parser.add_argument("--probe-mode", choices=("pread", "aio-pair", "smp", "pkg"), default="pread")
    parser.add_argument("--expect-pair-marker", action="store_true",
                        help="require a test-kernel console marker from the paired UFS path")
    parser.add_argument("--package-dir", type=Path,
                        help="cached pkg, figlet, oniguruma, jq and tree archives for --probe-mode pkg")
    parser.add_argument("--pkg-archive", type=Path,
                        help="cached official pkg.pkg for an offline installed-UFS add/check")
    parser.add_argument("--log-dir", type=Path)
    parser.add_argument("image", type=Path, help="installed raw image to copy before test")
    args = parser.parse_args()
    if args.materialize and args.probe_mode != "pkg":
        parser.error("--materialize requires --probe-mode pkg")
    if args.samples != 1 and args.probe_mode not in ("smp", "pkg"):
        parser.error("repeated samples require --probe-mode smp or pkg")
    if args.probe_mode == "aio-pair" and args.fs != "ufs":
        parser.error("paired AIO probe requires installed UFS")
    if args.expect_pair_marker and args.probe_mode != "aio-pair":
        parser.error("--expect-pair-marker requires --probe-mode aio-pair")
    if args.probe_mode == "aio-pair":
        args.probe_source = Path(__file__).with_name("NativeAIOPair.c")
        args.success_marker = "Native UFS AIO pair passed"
    if args.probe_mode == "smp":
        args.probe_source = Path(__file__).with_name("NativeSMP.c")
        args.success_marker = "Native SMP passed"
    if args.probe_mode == "pkg":
        if not args.package_dir or args.pkg_archive:
            parser.error("package probe requires --package-dir alone")
        args.probe_source = Path(__file__).with_name("NativePkg.c")
        args.success_marker = "Native packages passed"
    args.probe_source = args.probe_source.expanduser().resolve(strict=True)
    args.success_marker = args.success_marker.encode("ascii")
    args.fastcall_marker = args.fastcall_marker.encode("ascii")
    if args.pkg_archive:
        args.pkg_archive = args.pkg_archive.expanduser().resolve(strict=True)
        if args.fs != "ufs":
            parser.error("--pkg-archive requires verified UFS")
    archives = {"pkg": args.pkg_archive} if args.pkg_archive else {}
    if args.probe_mode == "pkg":
        archives = {name: args.package_dir / (name + ".pkg")
                    for name in ("pkg", "figlet", "oniguruma", "jq", "tree")}
    for name, path in archives.items():
        manifest = json.loads(subprocess.check_output(["tar", "-xOf", path, "+COMPACT_MANIFEST"]))
        abi = f"FreeBSD:15:{'aarch64' if args.arch == 'arm64' else 'amd64'}"
        if manifest.get("name") != name or manifest.get("abi") != abi:
            parser.error(f"expected cached {name} archive for {abi}")
        print(name, manifest["version"], abi, flush=True)
    source = args.image.expanduser().resolve(strict=True)
    if boot.disk_format(source) != "raw":
        raise ValueError("Expected an installed raw image")
    runtime = boot.runtime(args.arch, firmware=os.getenv("QEMU_FIRMWARE"), accel=args.accel)
    token = secrets.token_hex(4)
    args.logs = args.log_dir or ROOT / ".build/native-pread" / f"{args.arch}-{args.fs}-{token}"
    args.logs.mkdir(parents=True)
    cache = installer.reference.CACHE
    cache.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=cache) as directory:
        work = Path(directory)
        media = installer.reference.media(args.arch, args.fetch, work)
        disk = work / "installed.raw"
        clone(source, disk)
        try:
            reference(args, work, media, runtime, token, prepare=True)
            prepared, logs = disk, args.logs
            repeat = args.samples if args.probe_mode == "pkg" else 1
            results = {"GENERIC": [], "SwiftBSD": []}
            for sample in range(repeat):
                run = work
                if repeat > 1 or args.materialize:
                    run = work / str(sample + 1)
                    run.mkdir()
                    args.logs = logs / run.name
                    args.logs.mkdir()
                    disk = run / "installed.raw"
                    clone(prepared, disk, materialize=args.materialize)
                if args.probe_mode == "pkg":
                    clone(prepared, run / "generic.raw", materialize=args.materialize)
                    generic = reference(args, run, media, runtime, token, prepare=False, benchmark=True)
                guest = swiftbsd(args, run, runtime, token)
                reference(args, run, media, runtime, token, prepare=False)
                if args.probe_mode == "pkg":
                    results["GENERIC"].append(generic)
                    results["SwiftBSD"].append(guest)
            if repeat > 1:
                package_summary(results)
        except Exception:
            # Keep the exact private disk that failed an import or cold check.
            # The source image is never attached to either guest.
            failure = args.logs / "failed-installed.raw"
            clone(disk, failure)
            raise
        print(f"FreeBSD {args.arch} {args.fs} cold filesystem check passed", flush=True)


if __name__ == "__main__":
    try:
        main()
    except (ValueError, OSError, RuntimeError, subprocess.SubprocessError) as error:
        sys.exit(str(error))
