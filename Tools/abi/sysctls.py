#!/usr/bin/env python3
"""Exercise the release sysctl(8) and compare guest inventories on one architecture."""
import argparse
import hashlib
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile

import reference
import top


# Require stable, readable leaves in both guests. Hardware-dependent
# subtrees and total inventory size can vary between boots.
CORE = {
    "kern.ostype": "string", "kern.osrelease": "string", "kern.osreldate": "integer",
    "kern.hostname": "string", "hw.ncpu": "integer", "hw.machine": "string",
    "hw.machine_arch": "string", "hw.pagesize": "integer", "vm.loadavg": "opaque",
    "vm.stats.vm.v_page_size": "unsigned integer",
}
# Probe commonly used leaves independently of tree traversal. Keep commands
# short enough for a slow serial console. -i ignores missing names only.
OPTIONAL = (
    "hw.model hw.pagesizes hw.usermem hw.clockrate hw.floatingpoint",
    "kern.hz kern.osrevision kern.posix1version kern.job_control kern.saved_ids",
    "kern.domainname kern.bootfile kern.boot_id kern.hostid kern.hostuuid kern.disks",
    "kern.ipc.shmmax kern.ipc.somaxconn kern.ipc.maxsockbuf kern.iov_max kern.openfiles",
    "kern.sched.name kern.timecounter.hardware kern.threads.max_threads_per_proc",
    "kern.supported_archs kern.features.inet6 vfs.usermount security.bsd.see_other_uids",
    "vm.vmtotal vm.ndomains vm.swap_reserved",
)
UNKNOWN = "kern.nonexistent_sysctl_probe"
NAMES = " ".join(CORE)
METADATA = "kern.ostype hw.ncpu vm.stats.vm.v_page_size"
COMMANDS = {
    "names": "-aN", "types": "-at", "all": "-a", "subtree": "-N kern.smp",
    "named": NAMES, "direct": "-N " + NAMES, "typed": "-t " + NAMES,
    "formats": "-F " + METADATA, "descriptions": "-d " + METADATA,
    "number": "-n vm.stats.vm.v_page_size",
    "unknown": "-N " + UNKNOWN, "no-name": "-N", "no-type": "-t",
    **{f"extra{i}": "-it " + names for i, names in enumerate(OPTIONAL)},
}


# These writes only run in fresh, disposable single-user guests, after
# inventory capture. Hex output avoids sending binary data over the tty.
HOST = "kern.hostid kern.domainname kern.hostuuid"
ZERO_UUID = "00000000-0000-0000-0000-000000000000"
LONG_UUID = "kern.hostuuid=" + "a" * 64
IDENTITY = {
    "defaults": ("-n " + HOST, ["0", "", ZERO_UUID]),
    "hostfmt": ("-F " + HOST + " kern.boot_id",
                ["kern.hostid: LU", "kern.domainname: A", "kern.hostuuid: A", "kern.boot_id: "]),
    "boot1": ("-xn kern.boot_id", None),
    "boot2": ("-xn kern.boot_id", None),
    "setid": ("kern.hostid=4294967304", ["kern.hostid: 0 -> 4294967304"]),
    "setuuid": ("kern.hostuuid=nothex", [f"kern.hostuuid: {ZERO_UUID} -> nothex"]),
    "setdomain": ("kern.domainname=test.invalid", ["kern.domainname:  -> test.invalid"]),
    "changed": ("-n " + HOST, ["4294967304", "test.invalid", "nothex"]),
    "clear": ("kern.domainname=", ["kern.domainname: test.invalid -> "]),
    "cleared": ("-n kern.domainname", [""]),
    "toolong": (LONG_UUID, ["kern.hostuuid: nothex", f"sysctl: {LONG_UUID}: Invalid argument"]),
}


def commands(identity):
    yield from COMMANDS.items()
    if identity:
        for name, (args, _) in IDENTITY.items():
            yield name, args


def exercise(send, until, stock=False, *, identity=False):
    if stock:
        send("sha256 /sbin/sysctl; echo SHA-''OK")
        until(b"SHA-OK")
    send("stty -echo; echo SYS-''READY")
    until(b"SYS-READY")
    for tag, args in commands(identity):
        # Split sentinel literals so a shell echo cannot satisfy until().
        send(f"echo BEGIN-''{tag}; /sbin/sysctl {args}; echo EXIT-''{tag}-$?; echo DONE-''{tag}")
        until(f"DONE-{tag}".encode(), 240)


def transcript(data, *, identity=False):
    data = data.replace(b"\r", b"").decode("utf-8", "replace")
    results = {}
    for tag, args in commands(identity):
        _, begin, tail = data.partition(f"\nBEGIN-{tag}\n")
        body, end, data = tail.partition(f"EXIT-{tag}-")
        status, _, data = data.partition("\n")
        if not begin or not end or not data.startswith(f"DONE-{tag}"):
            raise ValueError(f"incomplete command sysctl {args}")
        expected = "1" if tag in ("unknown", "no-name", "no-type", "toolong") else "0"
        if status != expected:
            raise ValueError(f"sysctl {args} exited {status}, expected {expected}: {body[-300:]}")
        results[tag] = body.splitlines()
    if identity:
        for tag, (args, expected) in IDENTITY.items():
            if expected is not None and results[tag] != expected:
                raise ValueError(f"unexpected sysctl {args} response: {results[tag]!r}")
        boot = results["boot1"]
        if len(boot) != 1 or boot != results["boot2"] or not re.fullmatch(
                r"Format: Length:16 Dump:0x[0-9a-f]{32}", boot[0]):
            raise ValueError("kern.boot_id must return 16 stable bytes")
    return results


def fields(lines):
    result = {}
    for line in lines:
        name, sep, value = line.rpartition(": ")
        if not sep or not name or name in result:
            raise ValueError(f"invalid or repeated sysctl row {line!r}")
        result[name] = value
    return result


def verify(results, cpu, cpus):
    names = results["names"]
    types = fields(results["types"])
    if len(names) != len(set(names)) or not CORE.keys() <= set(names):
        raise ValueError("sysctl -aN repeated or omitted required names")
    if results["direct"] != list(CORE) or fields(results["typed"]) != CORE:
        raise ValueError("wrong named sysctl -N or -t result")
    if results["number"] != ["4096"]:
        raise ValueError("wrong page size from sysctl -n")
    if fields(results["formats"]) != dict(zip(METADATA.split(), ("A", "I", "IU"))):
        raise ValueError("wrong sysctl -F formats")
    descriptions = fields(results["descriptions"])
    if list(descriptions) != METADATA.split() or not all(descriptions.values()):
        raise ValueError("missing sysctl -d description")
    for name, expected in CORE.items():
        if types.get(name) != expected:
            raise ValueError(f"sysctl -at expected {name}: {expected}")
    subtree = [name for name in names if name.startswith("kern.smp.")]
    if "kern.smp.cpus" not in subtree or results["subtree"] != subtree:
        raise ValueError("wrong sysctl -N kern.smp subtree")
    if results["unknown"] != [f"sysctl: unknown oid '{UNKNOWN}'"]:
        raise ValueError("wrong unknown oid diagnostic")
    for tag in ("no-name", "no-type"):
        if not results[tag] or not results[tag][0].startswith("usage: sysctl "):
            raise ValueError(f"missing usage for sysctl {COMMANDS[tag]}")

    # -a skips nodes, some opaque values and CTLFLAG_SKIP. Other values
    # contain newlines. Check a small subset, never count its lines as keys.
    expected = {"kern.ostype": "FreeBSD", "kern.osrelease": "15.2-RELEASE",
                "kern.osreldate": "1502000", "hw.machine": cpu, "hw.ncpu": str(cpus),
                "hw.machine_arch": "aarch64" if cpu == "arm64" else cpu,
                "hw.pagesize": "4096", "vm.stats.vm.v_page_size": "4096"}
    for tag in ("named", "all"):
        # The hostname may be empty on the single-user installer.
        values = fields(line for line in results[tag] if line.partition(": ")[0] in CORE)
        if values.keys() != CORE.keys() or not expected.items() <= values.items():
            raise ValueError(f"wrong sysctl {COMMANDS[tag]} values: {values}")
        if not re.fullmatch(r"\{ (\d+\.\d+ ){3}\}", values["vm.loadavg"]):
            raise ValueError(f"invalid vm.loadavg {values['vm.loadavg']!r}")


def inventory(log, cpu, cpus, output, digest=None, *, identity=False, reused=False):
    data = log.read_bytes()
    if digest:
        observed = re.findall(rb"^SHA256 \(/sbin/sysctl\) = ([a-f0-9]{64})\r?$", data, re.M)
        if observed != [digest.encode()]:
            raise ValueError("different /sbin/sysctl binaries on FreeBSD and SwiftBSD")
    if identity and reused and b"BEGIN-defaults" not in data:
        print("Reused stock log lacks identity checks. Testing identity on SwiftBSD only.")
        identity = False
    results = transcript(data, identity=identity)
    if identity:
        print(f"{log.stem} host identity reads, writes and boot ID checks passed")
    names = results["names"]
    output.write_text("".join(name + "\n" for name in names))
    types = fields(results["types"])
    nodes = sum(kind == "node" for kind in types.values())
    uma = sum(name.startswith("vm.uma.") for name in names)
    print(f"{log.stem} -aN {len(names)} names ({uma} vm.uma.*), -at {len(types)} entries "
          f"({nodes} nodes), -a {len(results['all'])} output lines", flush=True)
    verify(results, cpu, cpus)
    optional = fields(line for i in range(len(OPTIONAL)) for line in results[f"extra{i}"])
    return set(names), types, optional


def compare(stock, swift, output):
    names, types, optional = stock
    other, other_types, other_optional = swift
    rows = ["name\tFreeBSD -at\tSwiftBSD -at\n"]
    conflicts = []
    for key in sorted(names | other):
        rows.append(f"{key}\t{types.get(key, '')}\t{other_types.get(key, '')}\n")
        if key in types and key in other_types and types[key] != other_types[key]:
            conflicts.append(key)
    output.write_text("".join(rows))
    print(f"Enumerated names shared {len(names & other)}, FreeBSD only {len(names - other)}, "
          f"SwiftBSD only {len(other - names)}, type differences {len(conflicts)}. See {output}")
    missing = sorted(optional.keys() - other_optional.keys())
    if missing:
        print("Optional direct -t lookups only available on FreeBSD: " + " ".join(missing))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--arch", choices=reference.RELEASE, required=True)
    parser.add_argument("--cpus", type=int, choices=range(1, 5), default=1)
    parser.add_argument("--identity", action="store_true",
                        help="also test host identity reads and writes in disposable guests")
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--only", choices=("swiftbsd", "freebsd"))
    mode.add_argument("--reference-log", type=Path, help="reuse a previous FreeBSD serial log")
    parser.add_argument("--kernel", type=Path)
    parser.add_argument("--image", type=Path)
    parser.add_argument("--log-dir", type=Path, default=reference.CACHE)
    parser.add_argument("--fetch", action="store_true", help="allow verified mini-memstick download")
    parser.add_argument("--firmware", type=Path, default=os.getenv("QEMU_FIRMWARE"))
    parser.add_argument("--qemu")
    parser.add_argument("--accel", choices=("auto", "hvf", "tcg"), default="tcg",
                        help="FreeBSD acceleration mode (SwiftBSD uses TCG)")
    args = parser.parse_args()
    cpu = args.arch
    arm = cpu == "arm64"
    qemu = shutil.which(args.qemu or ("qemu-system-aarch64" if arm else "qemu-system-x86_64"))
    if not qemu:
        parser.error("Install the matching QEMU emulator")
    build = reference.BUILD if arm else reference.BUILD / "x86_64"
    kernel = args.kernel or build / ("base.elf" if arm else "Full.img")
    image = args.image or build / "base.img"
    digest = None
    if args.only != "freebsd":
        if not kernel.is_file() or not image.is_file():
            parser.error(f"Build {kernel} and {image} or pass --kernel and --image")
        executable = reference.programs(image, cpu, include=(b"/sbin/sysctl",))["/sbin/sysctl"]
        digest = hashlib.sha256(executable).hexdigest()
        print(f"{cpu} /sbin/sysctl SHA256 {digest}", flush=True)
    args.log_dir.mkdir(exist_ok=True, parents=True)
    if args.only != "swiftbsd":
        log = args.reference_log or args.log_dir / f"sysctls-{cpu}-freebsd.log"
        if not args.reference_log:
            firmware = args.firmware or Path(qemu).resolve().parents[1] / "share/qemu"
            reference.CACHE.mkdir(exist_ok=True, parents=True)
            with tempfile.TemporaryDirectory(dir=reference.CACHE) as temp:
                work = Path(temp)
                media = reference.media(cpu, args.fetch, work)
                # The reference VM expects a second, read-only drive.
                payload = work / "empty.img"
                payload.write_bytes(bytes(512))
                argv = reference.command(cpu, qemu, firmware, media, payload, args.accel, cpus=args.cpus)
                print(f"Booting FreeBSD GENERIC, log {log}", flush=True)
                reference.run(cpu, argv, log, timeout=600,
                              exercise=lambda send, until: exercise(send, until, True, identity=args.identity))
        stock = inventory(log, cpu, args.cpus, args.log_dir / f"sysctls-{cpu}-freebsd.names", digest,
                          identity=args.identity, reused=args.reference_log is not None)
    if args.only != "freebsd":
        log = args.log_dir / f"sysctls-{cpu}-swiftbsd.log"
        argv = top.swift_command(arm, qemu, kernel, image, args.cpus)
        print(f"Booting SwiftBSD, log {log}", flush=True)
        with reference.console(argv, log, timeout=600) as (guest, _, send, until):
            until(b"RETURN for /bin/sh:")
            send("")
            until(b" # ")
            exercise(send, until, identity=args.identity)
            send("/sbin/reboot -pq")
            if guest.wait(timeout=25):
                raise RuntimeError(f"SwiftBSD shutdown failed, see {log}")
        swift = inventory(log, cpu, args.cpus, log.with_suffix(".names"), identity=args.identity)
    if not args.only:
        compare(stock, swift, args.log_dir / f"sysctls-{cpu}.tsv")
    print(f"{cpu} sysctl CLI checks passed")


if __name__ == "__main__":
    try:
        main()
    except (KeyError, ValueError, RuntimeError, OSError, subprocess.SubprocessError) as error:
        sys.exit(str(error))
