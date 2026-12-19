"""Test the UTM bundles without launching UTM or touching any existing VM."""
import json
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch
import uuid

if __package__:
    from . import utm
else:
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
        self.assertFalse(config["QEMU"]["PS2Controller"])
        self.assertEqual(config["Input"], {"UsbBusSupport": "3.0", "UsbSharing": False, "MaximumUsbShare": 0})
        self.assertEqual(config["Network"], [])
        self.assertNotIn("read-only", config["Information"]["Notes"])
        args = config["QEMU"]["AdditionalArguments"]
        self.assertIn("-nic none", args)
        self.assertNotIn("netdev", " ".join(args))
        self.assertIn("-device virtio-blk-pci,disable-modern=on,addr=0x05,serial=SwiftBSD-root,drive=driveSystem,bootindex=1", args)

    def test_console_network_opt_in(self):
        for mode in (["--bsdinstall"], ["--recover", "old.qcow2"]):
            bundle = self.root / f"{mode[0][2:]}.utm"
            argv = ["utm.py", "amd64", str(bundle), "--resources", str(self.root), "--network", *mode]
            with self.subTest(mode=mode), patch.object(sys, "argv", argv), \
                    patch.object(utm, "recover_disk"), patch.object(utm.subprocess, "run"), patch("builtins.print"):
                utm.main()
                config = plistlib.loads((bundle / "config.plist").read_bytes())
                self.assertEqual(config["Network"], [])
                args = config["QEMU"]["AdditionalArguments"]
                self.assertNotIn("-nic none", args)
                self.assertNotIn("hostfwd", " ".join(args))
                self.assertEqual([arg for arg in args if "netdev" in arg], [
                    "-netdev user,id=net0",
                    "-device virtio-net-pci,disable-modern=on,addr=0x06,netdev=net0",
                ])
        with self.assertRaisesRegex(ValueError, "--bsdinstall or --recover"):
            utm.create("amd64", self.bundle, self.root, network=True)

    @unittest.skipUnless(shutil.which("qemu-img"), "qemu-img not installed")
    def test_installed_arm64_hvf(self):
        disk = self.root / "Powered off.raw"
        raw = bytes(510) + b"\x55\xaaEFI PART" + bytes(504) + b"x" * 512
        disk.write_bytes(raw)
        args = ["utm.py", "arm64", str(self.bundle), "--resources", str(self.root),
                "--installed", str(disk), "--network"]
        with patch.object(sys, "argv", args), patch("builtins.print") as message:
            utm.main()
            self.assertIn("without an ISO", message.call_args.args[0])
        self.assertEqual(disk.read_bytes(), raw)
        data = self.bundle / "Data"
        subprocess.run(["qemu-img", "compare", "-q", "-f", "raw", "-F", "qcow2",
                        disk, data / utm.DISK_IMAGE], check=True)
        self.assertEqual((data / "efi_vars.fd").read_bytes(), b"arm variables")
        cfg = plistlib.loads((self.bundle / "config.plist").read_bytes())
        self.assertEqual(cfg["System"]["Architecture"], "aarch64")
        self.assertEqual(cfg["System"]["Target"], "virt")
        self.assertEqual(cfg["System"]["CPUCount"], 4)
        self.assertEqual(cfg["System"]["MemorySize"], 3072)
        self.assertTrue(cfg["QEMU"]["Hypervisor"])
        self.assertTrue(cfg["QEMU"]["UEFIBoot"])
        self.assertEqual(cfg["QEMU"]["MachinePropertyOverride"], "gic-version=3,acpi=off")
        self.assertEqual(cfg["Input"]["UsbBusSupport"], "3.0")
        self.assertEqual(cfg["Display"][0]["Hardware"], "virtio-ramfb")
        drive, = cfg["Drive"]
        self.assertEqual(drive["ImageName"], utm.DISK_IMAGE)
        self.assertFalse(drive["ReadOnly"])
        self.assertEqual(drive["Interface"], "None")
        extra = cfg["QEMU"]["AdditionalArguments"]
        self.assertIn("-device virtio-blk-device,drive=drive" + drive["Identifier"] +
                      ",serial=SwiftBSD-root,bootindex=1", extra)
        self.assertIn("-global virtio-mmio.force-legacy=true", extra)
        self.assertIn("-device virtio-rng-device", extra)
        self.assertIn("-netdev user,id=net0", extra)
        self.assertIn("-device virtio-net-device,netdev=net0", extra)
        self.assertNotIn("hostfwd", " ".join(extra))
        self.assertEqual(cfg["Network"], [])

    def test_installed_arm64_offline_and_source_constraints(self):
        offline = utm.installed_arm64_configuration("Offline")["QEMU"]["AdditionalArguments"]
        self.assertIn("-nic none", offline)
        self.assertNotIn("netdev", " ".join(offline))
        disk = self.root / "source.raw"
        for arch, opts in (("amd64", dict(installed=disk)),
                           ("arm64", dict(installed=self.root / "old.utm")),
                           ("arm64", dict(installed=disk, bsdinstall=True)),
                           ("arm64", dict(installed=disk, recover=disk))):
            with self.subTest(arch=arch, opts=opts), self.assertRaises(ValueError):
                utm.create(arch, self.bundle, self.root, **opts)
        self.assertFalse(self.bundle.exists())

    def test_recover_refuses_unsafe_sources(self):
        disk = self.root / "disk.raw"
        disk.write_bytes(bytes(510) + b"\x55\xaaEFI PART" + bytes(504))
        link = self.root / "symlink.raw"
        link.symlink_to(disk)
        with self.assertRaises(ValueError):
            utm.create("arm64", self.bundle, self.root, recover=disk)
        with self.assertRaises(ValueError):
            utm.create("amd64", self.bundle, self.root, recover=link)
        os.link(disk, self.root / "alias.raw")
        with self.assertRaisesRegex(ValueError, "hard links"):
            utm.create("amd64", self.bundle, self.root, recover=disk)
        backing = self.root / "chain.qcow2"
        backing.write_bytes(b"QFI\xfb" + (3).to_bytes(4, "big") + (512).to_bytes(8, "big") + bytes(496))
        with self.assertRaisesRegex(ValueError, "backing file"):
            utm.create("amd64", self.bundle, self.root, recover=backing)
        self.assertFalse(self.bundle.exists())

    def test_recover_refuses_active_disk(self):
        disk = self.root / "disk.raw"
        disk.write_bytes(bytes(1024))
        # macOS QEMU can disable locking entirely. Exercise that case too.
        script = ("import fcntl,sys; f=open(sys.argv[1], 'r+b'); "
                  "sys.platform=='darwin' or fcntl.lockf(f,fcntl.LOCK_EX); print('open',flush=True); input()")
        with subprocess.Popen([sys.executable, "-c", script, disk], stdin=subprocess.PIPE,
                              stdout=subprocess.PIPE) as holder:
            try:
                self.assertEqual(holder.stdout.readline(), b"open\n")
                with self.assertRaisesRegex(ValueError, "Power off"):
                    utm.create("amd64", self.bundle, self.root, recover=disk)
            finally:
                holder.communicate(b"\n")
        self.assertFalse(self.bundle.exists())

    def test_recover_refuses_ambiguous_or_external_bundle_drives(self):
        source = self.root / "old.utm"
        source.mkdir()
        config = utm.installer_configuration("amd64", "old")
        plist = source / "config.plist"
        with self.assertRaises(ValueError):
            utm.create("amd64", source / "nested.utm", self.root, recover=source)
        for names in ([], ["a.raw", "b.raw"], ["../../outside.raw"], ["/outside.raw"]):
            config["Drive"] = [{"ImageType": "Disk", "ImageName": name} for name in names]
            plist.write_bytes(plistlib.dumps(config))
            with self.assertRaises(ValueError):
                utm.create("amd64", self.bundle, self.root, recover=source)
        self.assertFalse(self.bundle.exists())

    @unittest.skipUnless(shutil.which("qemu-img"), "qemu-img not installed")
    def test_recover_raw_then_utm(self):
        source = self.root / "installed disk.raw"
        raw = bytes(510) + b"\x55\xaaEFI PART" + bytes(504) + b"a" * 512
        source.write_bytes(raw)
        utm.create("amd64", self.bundle, self.root, recover=source)
        self.assertEqual(source.read_bytes(), raw)
        original = self.bundle / "Data" / utm.DISK_IMAGE
        contents = original.read_bytes()
        next_vm = self.root / "second.utm"
        utm.create("amd64", next_vm, self.root, recover=self.bundle)
        self.assertEqual(original.read_bytes(), contents)
        disk = next_vm / "Data" / utm.DISK_IMAGE
        self.assertFalse(disk.samefile(original))
        subprocess.run(["qemu-img", "compare", "-q", "-f", "raw", "-F", "qcow2", source, disk], check=True)
        config = plistlib.loads((next_vm / "config.plist").read_bytes())
        self.assertEqual(config["System"]["Target"], "q35")
        self.assertEqual(config["Display"][0]["Hardware"], "VGA")
        self.assertTrue(config["QEMU"]["PS2Controller"])
        self.assertEqual(config["Input"]["UsbBusSupport"], "Disabled")
        self.assertEqual(config["Network"], [])
        self.assertIn("-nic none", config["QEMU"]["AdditionalArguments"])
        self.assertNotIn("netdev", " ".join(config["QEMU"]["AdditionalArguments"]))
        drive, = config["Drive"]
        self.assertEqual(drive["ImageName"], disk.name)
        self.assertIn("-device ide-hd,bus=ide.0,drive=driveSystem,bootindex=1",
                      config["QEMU"]["AdditionalArguments"])
        with self.assertRaises(FileExistsError):
            utm.create("amd64", self.bundle, self.root, recover=source)
        self.assertEqual(original.read_bytes(), contents)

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
