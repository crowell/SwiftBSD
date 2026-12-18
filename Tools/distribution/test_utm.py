"""Test the UTM bundles without launching UTM or touching any existing VM."""
import json
from pathlib import Path
import plistlib
import shutil
import subprocess
import tempfile
import unittest
from unittest.mock import patch
import uuid

import utm


class UTMTests(unittest.TestCase):
    def setUp(self):
        work = tempfile.TemporaryDirectory()
        self.addCleanup(work.cleanup)
        self.root = Path(work.name).resolve()
        self.bundle = self.root / "SwiftBSD Preview.utm"
        (self.root / "edk2-arm-vars.fd").write_bytes(b"arm variables")
        (self.root / "edk2-i386-vars.fd").write_bytes(b"x86 variables")

    def profile(self, arch, firmware):
        with patch.object(utm.subprocess, "run") as command:
            utm.create(arch, self.bundle, self.root)
        data = self.bundle / "Data"
        self.assertEqual((data / "efi_vars.fd").read_bytes(), firmware)
        raw = (self.bundle / "config.plist").read_bytes()
        self.assertNotIn(bytes(self.root), raw)
        config = plistlib.loads(raw)
        self.assertEqual((config["Backend"], config["ConfigurationVersion"]), ("QEMU", 4))
        self.assertEqual(config["Information"]["Name"], "SwiftBSD Preview")
        self.assertEqual(uuid.UUID(config["Information"]["UUID"]).version, 4)
        self.assertTrue(config["QEMU"]["UEFIBoot"])
        self.assertEqual(config["System"]["CPUCount"], 1)
        self.assertEqual(config["Input"]["UsbBusSupport"], "Disabled")
        cd, disk = config["Drive"]
        self.assertEqual(cd["ImageType"], "CD")
        self.assertTrue(cd["ReadOnly"])
        self.assertNotIn("ImageName", cd)
        self.assertEqual((disk["ImageType"], disk["Interface"]), ("Disk", "None"))
        self.assertFalse(disk["ReadOnly"])
        command.assert_called_once_with(
            ["qemu-img", "create", "-q", "-f", "qcow2", data / disk["ImageName"], "32G"], check=True)
        args = config["QEMU"]["AdditionalArguments"]
        self.assertIn("-serial null", args)
        self.assertIn("-netdev user,id=net0", args)
        self.assertNotIn("serial=", " ".join(args))
        self.assertFalse(any(arg.startswith("-drive") for arg in args))
        device, = [arg for arg in args if "virtio-blk" in arg]
        self.assertIn(f"drive=drive{disk['Identifier']},bootindex=1", device)
        return config, args

    def test_arm64(self):
        cfg, args = self.profile("arm64", b"arm variables")
        self.assertTrue(cfg["QEMU"]["Hypervisor"])
        self.assertEqual(cfg["System"]["Architecture"], "aarch64")
        self.assertEqual(cfg["System"]["Target"], "virt")
        self.assertEqual(cfg["System"]["MemorySize"], 7168)
        self.assertEqual(cfg["QEMU"]["MachinePropertyOverride"], "gic-version=3,acpi=off")
        self.assertEqual(cfg["Drive"][0]["Interface"], "SCSI")
        self.assertEqual(cfg["Display"][0]["Hardware"], "virtio-ramfb")
        self.assertIn("-global virtio-mmio.force-legacy=true", args)
        self.assertIn("-device virtio-blk-device,drive=driveSystem,bootindex=1", args)
        self.assertIn("-device virtio-net-device,netdev=net0", args)
        self.assertIn("-device usb-kbd,bus=xhci.0", args)
        self.assertIn("-device virtio-keyboard-device", args)
        self.assertIn("-device virtio-tablet-device", args)

    def test_amd64(self):
        cfg, args = self.profile("amd64", b"x86 variables")
        self.assertFalse(cfg["QEMU"]["Hypervisor"])
        self.assertEqual(cfg["System"]["Architecture"], "x86_64")
        self.assertEqual(cfg["System"]["Target"], "pc")
        self.assertEqual(cfg["System"]["MemorySize"], 6144)
        self.assertEqual(cfg["System"]["CPUFlagsRemove"], ["avx", "fsgsbase"])
        self.assertTrue(cfg["QEMU"]["PS2Controller"])
        self.assertEqual(cfg["QEMU"]["MachinePropertyOverride"], "max-ram-below-4g=3G,vmport=on")
        self.assertEqual(cfg["Drive"][0]["Interface"], "IDE")
        self.assertEqual(cfg["Display"][0]["Hardware"], "ramfb")
        self.assertIn("-device virtio-blk-pci,disable-modern=on,addr=0x05,drive=driveSystem,bootindex=1", args)
        self.assertIn("-device virtio-net-pci,disable-modern=on,addr=0x06,netdev=net0", args)

    def test_bsdinstall(self):
        with self.assertRaises(ValueError):
            utm.create("arm64", self.bundle, self.root, bsdinstall=True)
        with patch.object(utm.subprocess, "run"):
            utm.create("amd64", self.bundle, self.root, bsdinstall=True)
        config = plistlib.loads((self.bundle / "config.plist").read_bytes())
        self.assertEqual(config["System"]["Target"], "q35")
        self.assertEqual(config["System"]["MemorySize"], 3584)
        self.assertEqual(config["Display"][0]["Hardware"], "VGA")
        self.assertTrue(config["QEMU"]["PS2Controller"])
        self.assertEqual(config["Network"], [])
        args = config["QEMU"]["AdditionalArguments"]
        self.assertIn("-nic none", args)
        self.assertIn("-device virtio-blk-pci,drive=driveSystem,bootindex=1", args)

    def test_never_replace(self):
        self.bundle.mkdir()
        existing = self.bundle / "config.plist"
        existing.write_bytes(b"existing VM")
        with self.assertRaises(FileExistsError):
            utm.create("arm64", self.bundle, self.root)
        self.assertEqual(existing.read_bytes(), b"existing VM")
        self.assertFalse((self.bundle / "Data").exists())

    def test_cleanup_on_failure(self):
        with patch.object(utm.subprocess, "run", side_effect=FileNotFoundError):
            with self.assertRaises(FileNotFoundError):
                utm.create("arm64", self.bundle, self.root)
        self.assertFalse(self.bundle.exists())

    @unittest.skipUnless(shutil.which("qemu-img"), "qemu-img not installed")
    def test_blank_disk(self):
        utm.create("arm64", self.bundle, self.root)
        disk = self.bundle / "Data" / utm.DISK_IMAGE
        info = json.loads(subprocess.check_output(["qemu-img", "info", "--output=json", disk]))
        self.assertEqual(info["format"], "qcow2")
        self.assertEqual(info["virtual-size"], 32 << 30)
        self.assertNotIn("backing-filename", info)
        regions = json.loads(subprocess.check_output(["qemu-img", "map", "--output=json", disk]))
        self.assertEqual(sum(r["length"] for r in regions if r["zero"]), 32 << 30)


if __name__ == "__main__":
    unittest.main()
