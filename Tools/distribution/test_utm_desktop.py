"""Synthetic, offline UTM profile switching. No UTM installation or user VM is consulted."""
import hashlib
from pathlib import Path
import plistlib
import shutil
import struct
import subprocess
import sys
import tempfile
import unittest
from unittest import mock
import uuid

if __package__:
    from . import utm_desktop as tool
else:
    import utm_desktop as tool


class DesktopConfiguration(unittest.TestCase):
    def test_native_desktop_hardware(self):
        original = {"name": "SwiftBSD", "drive": str(uuid.uuid4()), "uuid": str(uuid.uuid4()),
                    "image": "System.qcow2"}
        cfg = tool.desktop_config(original)
        self.assertEqual(cfg["Information"]["UUID"], original["uuid"])
        self.assertEqual(cfg["Information"]["Name"], original["name"])
        self.assertEqual(cfg["System"]["Architecture"], "x86_64")
        self.assertEqual(cfg["System"]["Target"], "pc")
        self.assertEqual(cfg["System"]["CPU"], "max")
        self.assertEqual(cfg["System"]["CPUFlagsRemove"], ["avx", "fsgsbase"])
        self.assertEqual(cfg["System"]["MemorySize"], 6144)
        self.assertEqual(cfg["System"]["CPUCount"], 1)
        self.assertFalse(cfg["QEMU"]["Hypervisor"])
        self.assertTrue(cfg["QEMU"]["PS2Controller"])
        self.assertTrue(cfg["QEMU"]["UEFIBoot"])
        self.assertEqual(cfg["QEMU"]["MachinePropertyOverride"], "max-ram-below-4g=3G,vmport=on")
        self.assertEqual(cfg["Display"][0]["Hardware"], "ramfb")
        self.assertEqual(cfg["Input"]["UsbBusSupport"], "Disabled")
        self.assertEqual(cfg["Network"], [])
        drive, = cfg["Drive"]
        self.assertEqual(drive["ImageName"], original["image"])
        self.assertEqual(drive["Identifier"], original["drive"])
        self.assertEqual(drive["Interface"], "None")
        self.assertEqual(cfg["QEMU"]["AdditionalArguments"], [
            "-serial null", "-netdev user,id=net0", "-device virtio-net-pci,disable-modern=on,addr=0x06,netdev=net0",
            f"-device virtio-blk-pci,disable-modern=on,addr=0x05,drive=drive{original['drive']},"
            "serial=SwiftBSD-root,bootindex=1",
        ])

    @mock.patch.object(tool.sys, "platform", "darwin")
    @mock.patch.object(tool.subprocess, "run")
    def test_require_quit_fails_closed(self, run):
        for status in (0, 2, -9):
            run.return_value.returncode = status
            with self.assertRaisesRegex(ValueError, "quit UTM"):
                tool.require_quit()
        run.return_value.returncode = 1
        tool.require_quit()


@unittest.skipUnless(sys.platform == "darwin" and shutil.which("qemu-img"), "requires macOS and qemu-img")
class OfflineSwitch(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()
        self.bundle = self.root / "Synthetic VM.utm"
        self.archive = self.root / "Synthetic VM.utm.swiftbsd"
        self.alternate = self.archive / "alternate"
        self.image = self.root / "Desktop test.qcow2"
        self.checksum = self.root / (self.image.name + ".sha256")
        self.config = self.bundle / "config.plist"
        self.data = self.bundle / "Data"
        self.data.mkdir(parents=True)
        self.variables = self.data / "efi_vars.fd"
        self.variables.write_bytes(b"original console EFI")
        (self.root / "edk2-i386-vars.fd").write_bytes(b"fresh EFI")
        self.disk = self.data / "Synthetic Disk.qcow2"
        self.settings = tool.utm.installer_configuration("amd64", "Synthetic SwiftBSD", network=True)
        self.settings["Drive"][1].update(Identifier=str(uuid.uuid4()), ImageName=self.disk.name, Interface="IDE")
        self.settings["OriginalPreferences"] = "preserve"
        self.config.write_bytes(plistlib.dumps(self.settings))
        subprocess.run(["qemu-img", "create", "-q", "-f", "qcow2", self.disk, "2M"], check=True)
        self.original = self.files(self.bundle)
        self.make_image()
        for patch in (mock.patch.object(tool, "require_quit"),
                      mock.patch.object(tool.utm, "RESOURCES", self.root),
                      mock.patch.object(tool.utm, "require_idle")):
            patch.start()
            self.addCleanup(patch.stop)

    def make_image(self, ufs=True):
        raw = self.root / "synthetic.raw"
        data = bytearray(2 << 20)
        data[510:520] = b"\x55\xaaEFI PART"
        struct.pack_into("<QII", data, 512 + 72, 2, 128, 128)
        data[1024:1040] = uuid.UUID("c12a7328-f81f-11d2-ba4b-00a0c93ec93b").bytes_le
        if ufs:
            data[1152:1168] = uuid.UUID("516e7cb6-6ecf-11d6-8ff8-00022d09712b").bytes_le
        raw.write_bytes(data)
        subprocess.run(["qemu-img", "convert", "-f", "raw", "-O", "qcow2", raw, self.image], check=True)
        digest = hashlib.sha256(self.image.read_bytes()).hexdigest()
        self.checksum.write_text(f"{digest}  {self.image.name}\n")

    @staticmethod
    def files(folder):
        return {p.relative_to(folder): p.read_bytes() for p in folder.rglob("*") if p.is_file()}

    def test_backup_restore_and_resume_keep_both_systems(self):
        image = self.image.read_bytes()
        tool.switch(self.bundle, desktop=self.image)
        self.assertEqual(self.files(self.alternate), self.original)
        self.assertEqual(self.disk.read_bytes(), image)
        self.assertFalse(self.disk.samefile(self.image))
        self.assertEqual(self.variables.read_bytes(), b"fresh EFI")
        self.assertEqual(plistlib.loads(self.config.read_bytes())["Information"]["UUID"],
                         self.settings["Information"]["UUID"])
        self.variables.write_bytes(b"desktop EFI changes")
        subprocess.run(["qemu-img", "resize", "-q", "-f", "qcow2", self.disk, "3M"], check=True)
        desktop = self.files(self.bundle)
        tool.switch(self.bundle, restore=True)
        self.assertEqual(self.files(self.bundle), self.original)
        self.assertEqual(self.files(self.alternate), desktop)
        self.variables.write_bytes(b"console EFI changes")
        console = self.files(self.bundle)
        tool.switch(self.bundle)
        self.assertEqual(self.files(self.bundle), desktop)
        self.assertEqual(self.files(self.alternate), console)
        tool.switch(self.bundle, restore=True)
        self.assertEqual(self.files(self.bundle), console)
        self.assertEqual(self.image.read_bytes(), image)

    def test_convert_only_the_selected_console_and_keep_original(self):
        if __package__:
            from . import console_to_xfce
        else:
            import console_to_xfce
        seed = self.root / "seed.qcow2"

        def convert(args):
            self.assertEqual((args.image, args.seed, args.fetch), (self.bundle, seed, True))
            shutil.copyfile(self.image, args.output)
            args.output.with_suffix(".qcow2.sha256").write_text(hashlib.sha256(self.image.read_bytes()).hexdigest())

        with mock.patch.object(console_to_xfce, "prepare", side_effect=convert) as conversion:
            with self.assertRaisesRegex(ValueError, "different UTM"):
                tool.switch(self.bundle, seed=seed, expect_uuid=uuid.uuid4())
            conversion.assert_not_called()
            tool.switch(self.bundle, seed=seed, fetch=True, expect_uuid=self.settings["Information"]["UUID"])
            self.assertEqual(self.files(self.alternate), self.original)
            self.assertEqual(self.disk.read_bytes(), self.image.read_bytes())
            self.assertFalse(conversion.call_args.args[0].output.exists())
            with self.assertRaisesRegex(ValueError, "already exist"):
                tool.switch(self.bundle, seed=seed)
            conversion.assert_called_once()
            tool.switch(self.bundle, restore=True)
            self.assertEqual(self.files(self.bundle), self.original)

    def test_wrong_checksum_and_wrong_layout_leave_no_archive(self):
        for content in ("not a digest", "0" * 64 + "  another.qcow2", "0" * 64):
            self.checksum.write_text(content)
            with self.assertRaises(ValueError):
                tool.switch(self.bundle, desktop=self.image)
        self.make_image(ufs=False)
        with self.assertRaisesRegex(ValueError, "UFS"):
            tool.switch(self.bundle, desktop=self.image)
        self.assertFalse(self.archive.exists())
        self.assertEqual(self.files(self.bundle), self.original)

    def test_refuse_suspended_or_busy_machine(self):
        tool.utm.require_idle.side_effect = ValueError("busy")
        with self.assertRaisesRegex(ValueError, "busy"):
            tool.switch(self.bundle, desktop=self.image)
        tool.utm.require_idle.side_effect = None
        state = self.data / "saved-state"
        state.touch()
        with self.assertRaisesRegex(ValueError, "saved state"):
            tool.switch(self.bundle, desktop=self.image)
        state.unlink()
        subprocess.run(["qemu-img", "snapshot", "-c", "suspend", self.disk], check=True)
        with self.assertRaisesRegex(ValueError, "snapshots"):
            tool.switch(self.bundle, desktop=self.image)
        self.assertFalse(self.archive.exists())

    def test_invalid_or_ambiguous_bundle(self):
        symlink = self.root / "alias.utm"
        symlink.symlink_to(self.bundle)
        with self.assertRaises(ValueError):
            tool.switch(symlink, desktop=self.image)
        self.settings["System"]["Architecture"] = "aarch64"
        self.config.write_bytes(plistlib.dumps(self.settings))
        with self.assertRaises(ValueError):
            tool.switch(self.bundle, desktop=self.image)
        self.settings["System"]["Architecture"] = "x86_64"
        self.settings["Drive"].append(self.settings["Drive"][1])
        self.config.write_bytes(plistlib.dumps(self.settings))
        with self.assertRaises(ValueError):
            tool.switch(self.bundle, desktop=self.image)
        self.assertFalse(self.archive.exists())

    def test_no_clobber_or_switch_with_changed_backup(self):
        tool.switch(self.bundle, desktop=self.image)
        desktop = self.files(self.bundle)
        with self.assertRaisesRegex(ValueError, "already exist"):
            tool.switch(self.bundle, desktop=self.image)
        with self.assertRaisesRegex(ValueError, "already selected"):
            tool.switch(self.bundle)
        (self.alternate / "Data" / "efi_vars.fd").write_bytes(b"modified backup")
        with self.assertRaisesRegex(ValueError, "profile changed"):
            tool.switch(self.bundle, restore=True)
        self.assertEqual(self.files(self.bundle), desktop)

    def test_retry_after_atomic_swap_failure(self):
        rename = tool.rename

        def fail_at_swap(source, dest, flags):
            if flags == tool.SWAP:
                raise OSError("swap failed")
            rename(source, dest, flags)

        with mock.patch.object(tool, "rename", side_effect=fail_at_swap):
            with self.assertRaisesRegex(OSError, "swap failed"):
                tool.switch(self.bundle, desktop=self.image)
        self.assertEqual(self.files(self.bundle), self.original)
        staged = self.files(self.alternate)
        tool.switch(self.bundle)
        self.assertEqual(self.files(self.bundle), staged)
        self.assertEqual(self.files(self.alternate), self.original)

    def test_stop_if_vm_changes_during_import(self):
        prepare = tool.prepare

        def changed(*args):
            result = prepare(*args)
            self.variables.write_bytes(b"changed during import")
            return result

        with mock.patch.object(tool, "prepare", side_effect=changed):
            with self.assertRaisesRegex(ValueError, "VM changed"):
                tool.switch(self.bundle, desktop=self.image)
        self.assertEqual(self.variables.read_bytes(), b"changed during import")
        self.assertEqual(self.disk.read_bytes(), self.original[self.disk.relative_to(self.bundle)])
        self.assertTrue(self.alternate.is_dir())

    def test_restore_rejects_replaced_active_disk(self):
        tool.switch(self.bundle, desktop=self.image)
        replacement = self.root / "replacement.qcow2"
        shutil.copyfile(self.disk, replacement)
        replacement.replace(self.disk)
        with self.assertRaisesRegex(ValueError, "identity or disk"):
            tool.switch(self.bundle, restore=True)
        self.assertEqual(self.files(self.alternate), self.original)


if __name__ == "__main__":
    unittest.main()
