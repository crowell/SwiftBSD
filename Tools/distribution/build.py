#!/usr/bin/env python3
"""Build a portable, offline Xfce installer from the SwiftBSD checkout."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import zipfile

TOOLS = Path(__file__).resolve().parents[1]
ROOT = TOOLS.parent
sys.dont_write_bytecode = True
sys.path.insert(0, str(TOOLS))
import run

# Allowlist release inputs. Keep personal disks, credentials, test logs,
# the host toolchain and package caches out of the archive.
RUNTIME = (
    "Tools/data-disk.py", "Tools/run.py", "Tools/pack-base.py", "Tests/Display.py",
    "Tools/desktop/smoke.py", "Tools/desktop/session.py", "Tools/desktop/stage.py",
    "Tools/desktop/repository.py", "COMPATIBILITY.md",
)


def targets(arch):
    if arch == "arm64":
        return [".build/xfce-packages.elf", ".build/xfce-packages-hvf.elf"]
    return [".build/x86_64/XfcePackages.img"]


def payload(arch, firmware=None):
    names = [*RUNTIME, *targets(arch),
             f".build/xfce/{run.stage.repository.ABI[arch]}/xfce-pkg.img"]
    if firmware:
        names = [*RUNTIME, "Arch/uefi/smoke-packages.py"]
    files = {name: ROOT / name for name in names}
    if firmware:
        files["boot.raw"] = firmware
    files["swiftbsd"] = TOOLS / "distribution/launch.py"
    files["SwiftBSD.command"] = TOOLS / "distribution/SwiftBSD.command"
    files["README.md"] = TOOLS / "distribution/README.md"
    return files


def digest(path):
    sha = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1 << 20), b""):
            sha.update(block)
    return sha.hexdigest()


def package(arch, revision, files, output, firmware=None, *, cron=False):
    # Stable order, permissions, and ZIP timestamps for identical inputs.
    manifest = {"format": 1, "arch": arch, "revision": revision, "sha256": {}}
    if firmware:
        manifest["uefi"] = firmware
    if cron:
        if not firmware:
            raise ValueError("cron requires firmware boot")
        manifest["cron"] = True
    with output.open("xb") as raw:
        raw.write(b"#!/usr/bin/env python3\n")
        with zipfile.ZipFile(raw, "w") as archive:
            archive.writestr(zipfile.ZipInfo("__main__.py"), (TOOLS / "distribution/install.py").read_bytes())
            for name, source in sorted(files.items()):
                if source.resolve() != source or not source.is_file():
                    raise ValueError(f"Missing or linked release input {source}")
                info = zipfile.ZipInfo("payload/" + name)
                info.compress_type = zipfile.ZIP_DEFLATED
                sha = hashlib.sha256()
                with source.open("rb") as src, archive.open(info, "w") as dst:
                    for block in iter(lambda: src.read(1 << 20), b""):
                        sha.update(block)
                        dst.write(block)
                manifest["sha256"][name] = sha.hexdigest()
            archive.writestr(zipfile.ZipInfo("manifest.json"), json.dumps(manifest, sort_keys=True, indent=2))
    output.chmod(0o755)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--arch", required=True, choices=("arm64", "x86_64", "amd64"))
    parser.add_argument("--fetch", action="store_true", help="allow signed guest package downloads")
    parser.add_argument("--output", type=Path, default=ROOT / ".build/dist")
    parser.add_argument("--test", action="store_true",
                        help="require two offline boots of a clean installation before saving the bundle")
    parser.add_argument("--uefi", choices=("hvf", "tcg"),
                        help="self-starting GPT guest with this accelerator (requires EDK2 at runtime)")
    parser.add_argument("--cron", action="store_true", help="UEFI only, enable cron with private volatile tabs")
    parser.add_argument("--qemu", metavar="PATH", help="QEMU system emulator for --test")
    parser.add_argument("--code", metavar="PATH", help="EDK2 firmware image for --uefi with --test")
    parser.add_argument("--variables", metavar="PATH", help="amd64 OVMF variable template for --uefi with --test")
    options = parser.parse_args()
    arch = "x86_64" if options.arch == "amd64" else options.arch
    if options.cron and not options.uefi:
        parser.error("--cron requires --uefi")
    if options.uefi == "hvf" and arch != "arm64":
        parser.error("HVF firmware media require ARM64")
    # Host paths belong only to the temporary installation's test launch.
    # Keep the launcher in the caller's working directory for relative paths.
    test_options = []
    for flag in ("qemu", "code", "variables"):
        value = getattr(options, flag)
        if value is None:
            continue
        if not options.test:
            parser.error(f"--{flag} requires --test")
        if flag != "qemu" and not options.uefi:
            parser.error(f"--{flag} requires --uefi")
        if flag == "variables" and arch != "x86_64":
            parser.error("--variables requires an amd64 guest")
        if not value:
            parser.error(f"--{flag} needs a nonempty path")
        test_options.extend(["--" + flag, value])
    args = run.parse(["--packages", "--arch", arch, "--smoke"] + (["--fetch"] if options.fetch else []))
    staging = run.volume(args)
    # UEFI's own stage target generates an independent, self-starting
    # desktop. Only the verified base archive is shared with direct boot.
    for command in staging:
        if not options.uefi or command[0] == "Tools/fetch-rescue.sh":
            subprocess.run(command, cwd=ROOT, check=True)
    make = shutil.which("gmake") or shutil.which("make")
    if not make:
        raise ValueError("Install GNU Make")
    media = None
    if options.uefi:
        profile = "cron" if options.cron else "packages"
        target = profile + ("-arm64-image" if arch == "arm64" else "-image")
        flag = "STAGE_FLAGS=" + ("" if options.fetch else "--offline")
        subprocess.run([make, "-f", "Arch/uefi/Makefile", target, "AUTOSTART=1",
                        f"ACCEL={options.uefi}", flag], cwd=ROOT, check=True)
        suffix = "ARM64" if arch == "arm64" else ""
        if options.uefi == "hvf":
            suffix += "-hvf"
        directory = "cron" if options.cron else "standalone"
        media = ROOT / f".build/uefi/{directory}/XfcePackages{suffix}.img"
    else:
        mk = [] if arch == "arm64" else ["-f", "Arch/x86_64/Makefile"]
        subprocess.run([make, *mk, *targets(arch)], cwd=ROOT, check=True)
    revision = subprocess.check_output(["git", "rev-parse", "--short=12", "HEAD"],
                                       cwd=ROOT, text=True).strip()
    if subprocess.check_output(["git", "status", "--porcelain", "--", "Arch", "Config", "Kernel",
                                "Makefile", "Tools", "Tests/Display.py"], cwd=ROOT):
        revision += "-dirty"
    directory = options.output.expanduser().resolve()
    directory.mkdir(parents=True, exist_ok=True)
    variant = f"-uefi-{options.uefi}" if options.uefi else ""
    if options.cron:
        variant += "-cron"
    filename = f"SwiftBSD-{run.stage.repository.ABI[arch]}{variant}-{revision}.pyz"
    dest = directory / filename
    with tempfile.TemporaryDirectory(dir=directory) as tmp:
        path = Path(tmp) / filename
        print(f"Packaging {arch} desktop in {filename}", flush=True)
        package(arch, revision, payload(arch, media), path, options.uefi, cron=options.cron)
        checksum = digest(path)
        if options.test:
            trial = Path(tmp) / "desktop"
            subprocess.run([sys.executable, "-I", path, trial], check=True)
            subprocess.run([trial / "swiftbsd", "--test", *test_options], check=True)
            subprocess.run([trial / "swiftbsd", "--verify"], check=True)
            if digest(path) != checksum:
                raise ValueError("Installer changed during the desktop check")
        record = path.with_suffix(".pyz.sha256")
        record.write_text(f"{checksum}  {filename}\n", encoding="ascii")
        if os.path.lexists(dest) or os.path.lexists(directory / record.name):
            raise ValueError("An installer for this revision already exists. Choose another --output directory.")
        os.link(path, dest)
        os.link(record, directory / record.name)
    print(f"SHA256 {checksum}")
    print(dest)


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, run.Problem, subprocess.CalledProcessError) as error:
        sys.exit(f"Installer build failed. {error}")
