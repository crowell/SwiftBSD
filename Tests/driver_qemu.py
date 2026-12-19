"""Boot freestanding C contract tests on QEMU. No hardware passthrough."""
import argparse
from pathlib import Path
import os
import shutil
import subprocess
import sys
import tempfile


def boot(arch, image):
    arm = arch == "arm64"
    name = "qemu-system-aarch64" if arm else "qemu-system-x86_64"
    qemu = shutil.which(name)
    if not qemu:
        raise ValueError(f"Install {name} for the driver contract test")
    firmware = Path(os.getenv("QEMU_FIRMWARE", Path(qemu).resolve().parents[1] / "share/qemu"))
    with tempfile.TemporaryDirectory() as tmp:
        destination = Path(tmp) / "EFI/BOOT" / ("BOOTAA64.EFI" if arm else "BOOTX64.EFI")
        destination.parent.mkdir(parents=True)
        shutil.copyfile(image, destination)
        command = [qemu, "-nodefaults", "-display", "none", "-serial", "stdio", "-monitor", "none",
                   "-no-reboot", "-nic", "none", "-accel", "tcg", "-m", "512M", "-cpu", "max"]
        if arm:
            command += ["-machine", "virt", "-bios", firmware / "edk2-aarch64-code.fd"]
        else:
            command += ["-machine", "q35",
                        "-drive", f"if=pflash,format=raw,readonly=on,file={firmware}/edk2-x86_64-code.fd",
                        "-drive", f"if=pflash,format=raw,snapshot=on,file={firmware}/edk2-i386-vars.fd"]
        command += ["-drive", f"file=fat:ro:{tmp},format=raw,if=virtio,readonly=on"]
        try:
            result = subprocess.run(command, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=60)
        except subprocess.TimeoutExpired as exc:
            print((exc.stdout or b"")[-1000:].decode("utf8", "replace"), file=sys.stderr)
            raise
        marker = b"PASS i915 AUX and iwlwifi CSR/TLV contracts"
        if result.returncode or marker not in result.stdout or b"FAIL driver" in result.stdout:
            print(result.stdout[-1000:].decode("utf8", "replace"), file=sys.stderr)
            raise RuntimeError(f"{arch} driver check failed")
        print(f"{arch}: {marker.decode()}", flush=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("amd64", type=Path)
    parser.add_argument("arm64", type=Path)
    args = parser.parse_args()
    for target in ("amd64", "arm64"):
        boot(target, getattr(args, target))
