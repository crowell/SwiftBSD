#!/usr/bin/env python3
"""Run unmodified ATF programs from the FreeBSD release on two kernels."""
import argparse
import hashlib
import io
import os
from pathlib import Path
import runpy
import shutil
import subprocess
import tarfile
import tempfile

import reference

ROOT = reference.ROOT
# SHA256 from releases/{arm64/aarch64,amd64/amd64}/15.2-RELEASE/MANIFEST.
TESTS = {
    "arm64": "699edb959b6f31642bfc847ab2abee91a599530f320ba4d1ec98a63ef8c2ee5c",
    "amd64": "b682e816fd96ac3fab39e4eb9c5c18f15fd9d2e18067748a0950c10a0a3d083d",
}
# Independent ATF cases that need neither an installed Kyua database nor
# special host devices. Run every named case explicitly and check the result
# file as well as the exit status. A skip must never count as a pass.
WAIT_VARIANTS = ("waitpid waitid wait3 wait4 wait6 waitpid_options waitid_options "
                 "wait3_options wait4_options wait6_options")
LIBC = {
    "getrusage": "getrusage_err getrusage_sig",
    "getitimer": "getitimer_err setitimer_basic setitimer_err",
    "setrlimit": "setrlimit_current setrlimit_err setrlimit_nofile_1",
    "mkfifo": "mkfifo_stat",
    "getcontext": "getcontext_err setcontext_err",
    "issetugid": "issetugid_egid issetugid_euid issetugid_rgid issetugid_ruid",
    "kill": "kill_basic kill_err",
    "nanosleep": "nanosleep_basic nanosleep_err",
    "sigaction": "sigaction_basic sigaction_noflags sigaction_resethand",
    "sigqueue": "sigqueue_basic sigqueue_err",
    "sigtimedwait": "sigtimedwait_all0timeout",
    "wait_noproc": "wait " + WAIT_VARIANTS,
    "wait_noproc_wnohang": WAIT_VARIANTS,
    "truncate": "ftruncate_basic truncate_basic",
    "umask": "umask_fork umask_open umask_previous",
    "unlink": "unlink_basic unlink_fifo",
    "write": "write_pipe write_pos write_ret writev_iovmax",
    "getpid": "getpid_process getpid_thread",
    "gettimeofday": "gettimeofday_err gettimeofday_mono",
    "getsid": "getsid_current getsid_err getsid_process",
    "getgroups": "getgroups_err getgroups_getgid getgroups_setgid getgroups_zero",
    "clock_gettime": "clock_gettime_real",
    "dup": "dup2_basic dup2_err dup2_mode dup_err dup_mode",
    "fsync": "fsync_err fsync_sync",
    "link": "link_count link_err link_stat",
    "mkdir": "mkdir_err mkdir_mode mkdir_trail",
    "pipe2": "pipe2_basic pipe2_consume pipe2_nonblock pipe2_cloexec pipe2_einval",
    "socketpair": "inet null_sv socketpair_basic socketpair_nonblock socketpair_cloexec socketpair_stream",
    "stat": "stat_dir stat_err stat_size stat_symlink",
    "poll": "poll_basic poll_err",
    "mprotect": "mprotect_access mprotect_err mprotect_write",
    "mincore": "mincore_err mincore_resid",
}
LIBTHR = {
    "pthread_kill": "simple",
    "atfork": "preinit_atfork basic_atfork multi_atfork",
    "sigmask": "before_threads",
    "siglongjmp": "siglongjmp1",
    "sigsuspend": "sigsuspend",
    "barrier": "barrier",
    "equal": "pthread_equal",
    "once": "once1 once2 once3",
    "mutex": "mutex1 mutex2 mutex3 mutexattr1 mutexattr2",
    "join": "pthread_join",
    "detach": "pthread_detach",
    "rwlock": "rwlock1 rwlock_static",
    "sem": "unnamed",
}
CASES = {**LIBC, **LIBTHR}


def programs(cpu, directory):
    archive = directory / "tests.txz"
    reference.verify(archive, TESTS[cpu])
    # Both libc and libthr ship a kill_test, but each must have its own guest filename.
    requested = {"./usr/tests/lib/" + ("libc/sys/" if name in LIBC else "libthr/") +
                 ("kill" if name == "pthread_kill" else name) + "_test": name for name in CASES}
    found = {}
    with tarfile.open(archive, "r|xz") as tar:
        for member in tar:
            if member.name not in requested:
                continue
            name = requested.pop(member.name)
            if not member.isfile() or not 0 < member.size < 4 << 20:
                raise ValueError(f"Expected an ATF program at {member.name}")
            data = tar.extractfile(member).read()
            if data[:4] != b"\x7fELF" or int.from_bytes(data[18:20], "little") != reference.RELEASE[cpu][2]:
                raise ValueError(f"Wrong architecture for {member.name}")
            found[name] = data
    if requested:
        raise ValueError(f"Missing ATF programs {requested}")
    return found


def driver(prefix):
    lines = ["#!/bin/sh", "ulimit -c 0", "export __RUNNING_INSIDE_ATF_RUN=internal-yes-value",
             "failed=0 passed=0 xfail=0", "cd /tmp || exit 2",
             "run() {", '    prog="$1"; shift', '    for name do',
             '        echo "BEGIN $prog:$name"',
             '        mkdir work && cd work || exit 2',
             f'        {prefix}/atf-"$prog" -r result "$name"',
             '        rc=$?', '        result=$(cat result)',
             '        echo "ATF $prog:$name $rc $result"',
             '        case "$prog:$name:$rc:$result" in',
             '            mutex:mutexattr2:0:expected_failure:*"PR # 211802"*) xfail=1 ;;',
             '            *:0:passed) passed=$((passed + 1)) ;;',
             '            *) failed=1 ;;',
             '        esac',
             '        cd .. && rm -rf work || exit 2',
             '    done', '}']
    lines.extend(f"run {name} {cases}" for name, cases in CASES.items())
    count = sum(len(names.split()) for names in CASES.values())
    lines += ['echo "ATF $passed passed, $xfail expected failure, failure flag $failed"',
              f'[ "$failed" = 0 ] && [ "$((passed + xfail))" = {count} ] || exit 1',
              'echo "atf probe passed"']
    return ("\n".join(lines) + "\n").encode("ascii")


def build(cpu, directory):
    base = runpy.run_path(str(ROOT / "Tools/pack-base.py"))
    archive = directory / "base.txz"
    image = directory / "atf.img"
    site = base["site_files"](ROOT / "Config", archive, image)
    binaries = programs(cpu, directory)
    binaries["probe"] = driver("/usr/bin")
    machine = reference.RELEASE[cpu][2]
    reference.verify(archive, next(h for h, m in base["ARCHIVES"].items() if machine == m))
    with archive.open("rb") as source, tempfile.TemporaryDirectory(dir=directory) as work:
        temp = Path(work) / "atf.img"
        with temp.open("wb") as output:
            output.write(bytes(base["HEADER"].size))
            nodes = base["payloads"](source, output)
            base["add_site"](nodes, output, site)
            for name, data in binaries.items():
                entry = tarfile.TarInfo(f"./usr/bin/atf-{name}")
                entry.mode = 0o755
                path = base["absolute"](entry.name)
                if path in nodes:
                    raise ValueError(f"Unexpected base file {path!r}")
                output.write(bytes(-output.tell() % 4096))
                nodes[path] = base["Node"](entry, output.tell(), len(data))
                output.write(data)
            base["finish"](machine, nodes, output)
        temp.replace(image)


def stock(cpu, directory, args):
    binaries = programs(cpu, directory)
    qemu = shutil.which("qemu-system-" + ("aarch64" if cpu == "arm64" else "x86_64"))
    if not qemu:
        raise ValueError("Install QEMU for the selected architecture")
    firmware = Path(os.getenv("QEMU_FIRMWARE", Path(qemu).resolve().parents[1] / "share/qemu"))
    reference.CACHE.mkdir(exist_ok=True, parents=True)
    with tempfile.TemporaryDirectory(dir=reference.CACHE) as tmp:
        work = Path(tmp)
        disk = reference.media(cpu, args.fetch, work)
        path = work / "atf.tar"
        # The mini-memstick omits the private ATF runtime. Use the exact
        # release library in the Swift guest's base system, on /tmp only.
        base = runpy.run_path(str(ROOT / "Tools/pack-base.py"))
        source = directory / "base.txz"
        reference.verify(source, next(h for h, m in base["ARCHIVES"].items()
                                     if m == reference.RELEASE[cpu][2]))
        library = "libprivateatf-c.so.1"
        runtime = subprocess.check_output(["tar", "xOf", source, "./usr/lib/" + library])
        if runtime[:4] != b"\x7fELF":
            raise ValueError("Invalid ATF runtime")
        # newfs creates the mount root mode 0755. Tests dropping to
        # nobody need the standard sticky, writable /tmp permissions.
        script = [b"cd /tmp && chmod 1777 /tmp || exit 2"]
        with tarfile.open(path, mode="w", format=tarfile.USTAR_FORMAT) as archive:
            def add(name, data):
                entry = tarfile.TarInfo(name)
                entry.size, entry.mode = len(data), 0o755
                archive.addfile(entry, io.BytesIO(data))
            add(library, runtime)
            script.append(f'test "$(sha256 -q {library})" = {hashlib.sha256(runtime).hexdigest()} || exit 2'.encode())
            for name, data in binaries.items():
                add(f"atf-{name}", data)
                digest = hashlib.sha256(data).hexdigest()
                script.append(f'test "$(sha256 -q atf-{name})" = {digest} || exit 2'.encode())
            script.extend([b"LD_LIBRARY_PATH=/tmp /bin/sh /tmp/cases.sh", b'echo "ATF-EXIT $?"', b"echo REFERENCE-DONE"])
            add("cases.sh", driver("/tmp"))
            add("run.sh", b"\n".join(script) + b"\n")
        argv = reference.command(cpu, qemu, firmware, disk, path, args.accel)
        log = reference.CACHE / f"atf-{cpu}.log"
        data = reference.run(cpu, argv, log)
        for line in data.splitlines():
            if line.startswith(b"ATF "):
                print(line.decode(errors="replace"))
        if b"ATF-EXIT 0" not in data.splitlines() or b"atf probe passed" not in data.splitlines():
            raise SystemExit(f"Upstream ATF failed, see {log}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("mode", choices=("build", "fetch", "stock", "run"))
    parser.add_argument("cpu", choices=TESTS)
    parser.add_argument("--fetch", action="store_true")
    parser.add_argument("--accel", choices=("hvf", "tcg", "auto"), default="auto")
    args, rest = parser.parse_known_args()
    cpu = args.cpu
    directory = reference.BUILD if cpu == "arm64" else reference.BUILD / "x86_64"
    if args.mode == "run":
        guest = runpy.run_path(str(ROOT / "Tests/threads.py"))
        guest["run"](rest, (("atf", None),))
        return
    if rest:
        parser.error(f"Unexpected arguments {rest}")
    if args.mode == "fetch":
        path = directory / "tests.txz"
        directory.mkdir(exist_ok=True, parents=True)
        if not path.exists():
            platform = reference.RELEASE[cpu][0]
            url = f"https://download.freebsd.org/releases/{platform}/15.2-RELEASE/tests.txz"
            with tempfile.TemporaryDirectory(dir=directory) as tmp:
                output = Path(tmp) / "tests.txz"
                subprocess.run(["curl", "-fSL", "--proto", "=https", "--retry", "3", "-o", output, url],
                               check=True)
                reference.verify(output, TESTS[cpu])
                output.replace(path)
        reference.verify(path, TESTS[cpu])
    elif args.mode == "build":
        build(cpu, directory)
    else:
        stock(cpu, directory, args)


if __name__ == "__main__":
    main()
