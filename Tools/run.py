#!/usr/bin/env python3
"""Build and boot the FreeBSD Xfce desktop in QEMU from a SwiftBSD checkout."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import platform
import re
import shutil
import subprocess
import sys

sys.dont_write_bytecode = True
TOOLS = Path(__file__).resolve().parent
ROOT = TOOLS.parent
sys.path.insert(0, str(TOOLS / "desktop"))
import stage
import smoke


class Problem(Exception):
    """A setup issue with a user-actionable diagnostic."""


def parse(argv):
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False,
        epilog="First boot on Apple silicon with QEMU installed: "
               "python3 Tools/run.py --bootstrap-swift --fetch")
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--quick", action="store_true",
                      help="single-user desktop without networking or persistent storage (default)")
    mode.add_argument("--system", action="store_true",
                      help="boot rc, log in as root and enable IPv4 and persistent /data")
    mode.add_argument("--packages", action="store_true",
                      help="boot Xfce with pkg and a dedicated persistent disk")
    source = parser.add_mutually_exclusive_group()
    source.add_argument("--online", action="store_true",
                        help="guest pkg uses FreeBSD quarterly over HTTPS (interactive --packages default)")
    source.add_argument("--online-firefox", action="store_true",
                        help="with --packages --smoke, install Firefox from quarterly in Xfce Terminal")
    source.add_argument("--local", action="store_true",
                        help="use only staged packages and the offline package disk")
    parser.add_argument("--include", action="append", default=[], metavar="NAME",
                        help="stage another FreeBSD package and dependencies with --packages")
    smoke.disk_option(parser)
    parser.add_argument("--data-disk", metavar="PATH",
                        help="interactive --system or --packages disk, never automatically expanded")
    parser.add_argument("--doctor", action="store_true",
                        help="check prerequisites only, never install, download, build or boot")
    parser.add_argument("--firefox", action="store_true",
                        help="with --packages, open Xfce Terminal and the guest's installed Firefox")
    parser.add_argument("--firefox-gui", action="store_true",
                        help="with --online-firefox, test rendered pages and tabs on the second boot")
    parser.add_argument("--apps", action="store_true",
                        help="open Dillo and Xfce Terminal together on the desktop")
    parser.add_argument("--smoke", action="store_true",
                        help="test headlessly and shut down, using a disposable disk for --system")
    parser.add_argument("--fetch", action="store_true",
                        help="allow verified FreeBSD base and desktop downloads when needed")
    parser.add_argument("--bootstrap-swift", action="store_true",
                        help="allow the pinned macOS Swift toolchain download into .tools")
    parser.add_argument("--arch", choices=("arm64", "x86_64"),
                        help="guest CPU (default arm64 on Apple silicon, otherwise x86_64)")
    parser.add_argument("--gpu", choices=("virtio", "ramfb"),
                        help="VirtIO GPU for resizable ARM64 desktops, ramfb for fixed 1024x768")
    smoke.cpu_option(parser)
    parser.add_argument("--accel", default="auto", choices=("auto", "hvf", "tcg"),
                        help="use HVF on Apple silicon when available, otherwise TCG")
    parser.add_argument("--qemu", metavar="PATH", help="standalone QEMU system executable")
    args = parser.parse_args(argv)
    apple = platform.system() == "Darwin" and platform.machine().lower() in ("arm64", "aarch64")
    args.arch = args.arch or ("arm64" if apple else "x86_64")
    if args.gpu is None:
        args.gpu = "virtio" if args.arch == "arm64" and not args.smoke else "ramfb"
    if args.gpu == "virtio" and args.arch != "arm64":
        parser.error("--gpu virtio needs --arch arm64")
    if args.firefox and (not args.packages or args.smoke):
        parser.error("--firefox requires an interactive --packages desktop")
    if args.firefox_gui and (not args.online_firefox or args.apps):
        parser.error("--firefox-gui requires --online-firefox without --apps")
    if args.online_firefox:
        if not args.smoke or not args.packages:
            parser.error("--online-firefox requires --packages --smoke")
        args.online = True
    if (args.online or args.local) and not args.packages:
        parser.error("--online and --local require --packages")
    if args.online and args.include:
        parser.error("--include adds packages to the local repository. Use pkg install online.")
    if args.include and not args.packages:
        parser.error("--include requires --packages")
    if args.packages:
        # Keep normal smoke tests deterministic, and keep explicitly staged
        # packages selectable. Interactive desktops use the FreeBSD mirror.
        args.online = args.online or not (args.local or args.include or args.smoke)
        args.system = True
    args.hvf = apple and args.arch == "arm64"
    if args.accel == "hvf" and not args.hvf:
        parser.error("HVF needs an arm64 guest and Apple silicon. Use --accel tcg.")
    if args.bootstrap_swift and platform.system() != "Darwin":
        parser.error("--bootstrap-swift is for macOS. Install an Embedded Swift ELF toolchain.")
    if args.data_disk is not None and (not args.system or args.smoke):
        parser.error("--data-disk requires an interactive --system boot.")
    smoke.package_disk_defaults(parser, args, ROOT, not args.smoke)
    if args.system and not args.smoke:
        path = str(args.data_disk) if args.data_disk is not None else os.getenv("DATA_DISK", ".local/data.raw")
        if not path or "," in path:
            raise Problem("Use a nonempty data disk path without commas.")
        # As with Make, relative paths start at the checkout. Use an absolute
        # path so QEMU cannot interpret a user-provided prefix as a protocol.
        try:
            disk = ROOT / Path(path).expanduser()
        except RuntimeError as error:
            raise Problem(f"Could not expand the data disk path {path}") from error
        local = ROOT / ".local"
        if disk.is_symlink() or disk.is_dir() or (local in disk.parents and local.is_symlink()):
            raise Problem(f"Refusing a linked data disk, linked .local or directory at {disk}")
        args.data_disk = disk
    return args


def probe(executable, *options):
    try:
        result = subprocess.run([executable, *options], capture_output=True, text=True,
                                errors="replace", timeout=15, check=True)
    except (subprocess.SubprocessError, OSError) as error:
        raise Problem(f"Could not check {executable} {' '.join(options)} ({error})") from error
    return result.stdout + result.stderr


def emulator(args):
    arm = args.arch == "arm64"
    name = "qemu-system-aarch64" if arm else "qemu-system-x86_64"
    path = args.qemu or os.getenv("QEMU" if arm else "QEMU_X86") or name
    executable = shutil.which(os.path.expanduser(path))
    if not executable:
        hint = " On macOS, Homebrew users can run 'brew install qemu zstd'." if platform.system() == "Darwin" else ""
        raise Problem(f"Cannot execute {path}. Install {name} or pass --qemu PATH." + hint)
    executable = str(Path(executable).absolute())
    machine = "virt" if arm else "pc"
    if not re.search(r"^" + machine + r"\s+", probe(executable, "-machine", "help"), re.M):
        raise Problem(f"{executable} lacks the {machine} machine. Use --qemu with {name}.")
    accelerators = probe(executable, "-accel", "help").split()
    if args.accel == "auto":
        args.accel = "hvf" if args.hvf and "hvf" in accelerators else "tcg"
    if args.accel not in accelerators:
        raise Problem(f"{executable} lacks {args.accel} support. Check --qemu or --accel.")
    required = {"virtio-gpu-device" if args.gpu == "virtio" else "ramfb", "loader"}
    if arm:
        required.update(("virtio-keyboard-device", "virtio-tablet-device", "virtio-rng-device"))
    if args.system:
        suffix = "-device" if arm else "-pci"
        required.update(("virtio-net" + suffix, "virtio-blk" + suffix))
        if "user" not in probe(executable, "-machine", machine, "-netdev", "help").split():
            raise Problem("The system profile requires QEMU user networking (slirp). Try --quick.")
    devices = set(re.findall(r'name "([^"]+)"', probe(executable, "-device", "help")))
    if required - devices:
        raise Problem(f"Missing QEMU devices in {executable}: {', '.join(sorted(required - devices))}")
    if not args.smoke:
        backends = probe(executable, "-display", "help").split()
        if not {"cocoa", "gtk", "sdl"}.intersection(backends):
            raise Problem("Use standalone QEMU with Cocoa, GTK or SDL, or use --smoke for a headless test.")
    return executable


def compilers(arm):
    private = ROOT / ".tools/swift/usr/bin"
    tools = {"SWIFTC": "swiftc", "CLANG": "clang", "LD_LLD": "ld.lld"}
    if not arm:
        tools["OBJCOPY"] = "llvm-objcopy"
    selected = {}
    for key, name in tools.items():
        default = str(private / name) if (private / "swiftc").is_file() else name
        selected[key] = shutil.which(os.getenv(key, default))
    missing = [name for key, name in tools.items() if not selected[key]]
    if missing:
        raise Problem(f"Missing toolchain programs: {', '.join(missing)}")
    triple = "aarch64-none-none-elf" if arm else "x86_64-unknown-none-elf"
    output = probe(selected["SWIFTC"], "-print-target-info", "-target", triple,
                   "-enable-experimental-feature", "Embedded", "-strict-memory-safety")
    try:
        info = json.loads(output)
        paths = info["paths"]["runtimeLibraryImportPaths"]
        if not any((Path(p) / "Swift.swiftmodule" / (triple + ".swiftmodule")).is_file() for p in paths):
            raise Problem(f"{selected['SWIFTC']} lacks the Embedded Swift library for {triple}.")
        print(f"Swift    {info['compilerVersion']} ({triple})")
    except (KeyError, TypeError, ValueError) as error:
        raise Problem(f"Could not read Embedded Swift target information for {triple}.") from error


def volume(args):
    abi = stage.repository.ABI[args.arch]
    machine, archive = stage.MACHINES[abi]
    directory = ROOT / ".build/xfce" / abi
    image = directory / ("xfce-pkg.img" if args.packages else "xfce.img")
    for path in (directory, archive.parent, archive, image):
        if path.resolve() != path:
            raise Problem(f"Refusing a symlink in the guest build path {path}")
    sources = [TOOLS / "pack-base.py", *(TOOLS / "desktop" / name for name in
                ("stage.py", "repository.py", "panel.sh"))]
    if args.packages:
        sources += [TOOLS / "packages.py", TOOLS / "desktop/quarterly.py"]
    sources += [ROOT / "Config" / name for name in stage.BASE["SITE_FILES"]]
    if archive.is_file():
        sources.append(archive)
    header = stage.BASE["HEADER"]
    if not args.include and image.is_file() and image.stat().st_mtime_ns >= max(p.stat().st_mtime_ns for p in sources):
        with image.open("rb") as stream:
            data = stream.read(header.size)
        if len(data) == header.size:
            magic, cpu, size, count, table, strings = header.unpack(data)
            if (magic == b"SBF1" and cpu == machine and size == image.stat().st_size
                    and strings < size < stage.BASE["LIMIT"] and count and table >= header.size
                    and not table % 8 and strings == table + count * stage.BASE["ENTRY"].size):
                print(f"Desktop  Reusing local {image.relative_to(ROOT)}")
                return []
    commands = []
    if archive.is_file():
        sha = hashlib.sha256()
        with archive.open("rb") as stream:
            for block in iter(lambda: stream.read(1 << 20), b""):
                sha.update(block)
        if stage.BASE["ARCHIVES"].get(sha.hexdigest()) != machine:
            raise Problem(f"{archive} failed the pinned FreeBSD SHA-256 check. Move it aside before --fetch.")
    elif args.fetch:
        for name in ("rescue", "base.txz.part", "rescue.part"):
            target = archive.parent / name
            if target.is_symlink() or (target.exists() and (not target.is_file() or target.stat().st_nlink > 1)):
                raise Problem(f"Refusing unsafe download destination {target}")
        commands.append(["Tools/fetch-rescue.sh", args.arch])
    else:
        raise Problem("FreeBSD base archive missing. Add --fetch to download verified guest files.")
    if not args.fetch and not (directory / "packagesite.pkg").is_file():
        raise Problem("Desktop catalogue missing. Add --fetch to download verified guest packages.")
    print("Desktop  Stage verified packages " + ("with downloads allowed" if args.fetch else "offline"))
    commands.append([sys.executable, "Tools/desktop/stage.py", args.arch, "--xfce", "--image"]
                    + (["--packages"] if args.packages else [])
                    + [f"--include={name}" for name in args.include]
                    + ([] if args.fetch else ["--offline"]))
    return commands


def boot(args, qemu, make):
    # Only kernel build targets are used. Image targets could invoke the
    # network-enabled staging recipe even when downloads were not requested.
    if args.arch == "arm64":
        name = "xfce-packages" if args.packages else "xfce-system" if args.system else "xfce"
        suffix = "-hvf" if args.accel == "hvf" else ""
        build = [make, f".build/{name}{suffix}.elf"]
    else:
        image = "XfcePackages.img" if args.packages else "XfceSystem.img" if args.system else "Xfce.img"
        build = [make, "-f", "Arch/x86_64/Makefile", ".build/x86_64/" + image]
    launch = [sys.executable, "-u", "Tools/desktop/smoke.py", args.arch,
              "--system" if args.system else "--xfce", "--accel", args.accel, "--qemu", qemu,
              "--cpus", str(args.cpus), "--gpu", args.gpu]
    if args.packages:
        launch.append("--packages")
        if args.disk_gib:
            launch.extend(["--disk-gib", str(args.disk_gib)])
        if args.online:
            launch.append("--online-firefox" if args.online_firefox else "--online")
    if args.apps:
        launch.append("--apps")
    if args.firefox:
        launch.append("--firefox")
    if args.firefox_gui:
        launch.append("--firefox-gui")
    if not args.smoke:
        launch.append("--hold")
        if args.system:
            launch.extend(["--data-disk", str(args.data_disk)])
    return [build, launch]


def main(argv=None):
    args = parse(argv)
    errors = []
    if sys.version_info < (3, 9):
        raise Problem("Use Python 3.9 or newer.")
    if "," in str(ROOT):
        raise Problem("Use a checkout whose path contains no comma (QEMU device syntax).")
    print("SwiftBSD " + args.arch + (" system" if args.system else " quick") +
          (" headless test" if args.smoke else " desktop"))
    make = shutil.which("gmake") or shutil.which("make")
    if not make or "GNU Make" not in probe(make, "--version"):
        errors.append("Install GNU Make (gmake). On macOS install the Xcode command line tools.")
    try:
        qemu = emulator(args)
        print(f"QEMU     {qemu} ({args.accel})")
    except Problem as error:
        errors.append(str(error))
    try:
        staging = volume(args)
    except Problem as error:
        staging = []
        errors.append(str(error))
    install = args.bootstrap_swift and not (ROOT / ".tools/swift/usr/bin/swiftc").is_file()
    programs = set()
    if staging:
        programs.update(("openssl", "zstd"))
        if args.fetch:
            programs.add("curl")
        if len(staging) == 2:
            programs.add("tar")
            if not shutil.which("sha256sum"):
                programs.add("shasum")
    if install:
        programs.update(("curl", "shasum", "pkgutil"))
        if (ROOT / ".tools").is_symlink() or os.path.lexists(ROOT / ".tools/swift"):
            errors.append("Refusing to install into a linked .tools or replace an existing Swift directory.")
        print("Swift    Private macOS toolchain requested, with package hash and signer checks.")
    else:
        try:
            compilers(args.arch == "arm64")
        except Problem as error:
            hint = (" On macOS add --bootstrap-swift for the private Swift.org toolchain."
                    if platform.system() == "Darwin" else " Install Swift with Embedded ELF support.")
            errors.append(str(error) + hint)
    missing = sorted(p for p in programs if not shutil.which(p))
    if missing:
        errors.append(f"Install required programs: {', '.join(missing)}")
    if errors:
        for message in errors:
            print(f"  - {message}", file=sys.stderr)
        return 1
    if args.doctor:
        print("Preflight passed. No changes made.")
        return 0
    sys.stdout.flush()
    if install:
        subprocess.run(["Tools/bootstrap-swift-macos.sh"], cwd=ROOT, check=True)
        compilers(args.arch == "arm64")
    for command in staging:
        try:
            subprocess.run(command, cwd=ROOT, check=True)
        except subprocess.CalledProcessError as error:
            hint = "" if args.fetch else " Add --fetch to retrieve any missing packages."
            raise Problem("Guest image staging failed." + hint) from error
    build, launch = boot(args, qemu, make)
    if args.packages:
        print("pkg      " + ("FreeBSD quarterly via guest HTTPS" if args.online else
                             "Local staged subset only. Use --online for FreeBSD quarterly."), flush=True)
    subprocess.run(build, cwd=ROOT, check=True)
    smoke.expand_package_disk(args)
    if args.smoke:
        print("Testing the desktop and guest input. No persistent disk will be used.", flush=True)
    elif args.system:
        print("Guest root login with outbound IPv4 and access to host loopback. Only /data persists in "
              f"{args.data_disk}. Use one VM per disk. Press Enter here to shut down.", flush=True)
    else:
        print("Temporary root desktop, no guest network or disk. Press Enter here to shut down.", flush=True)
    subprocess.run(launch, cwd=ROOT, check=True)
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (OSError, Problem, subprocess.CalledProcessError) as error:
        sys.exit(f"SwiftBSD could not start. {error}")
    except KeyboardInterrupt:
        sys.exit(130)
