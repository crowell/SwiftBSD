"""Exercise macOS disk exchange on synthetic UTM bundles. No UTM or guests run."""
from pathlib import Path
import plistlib
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest import mock
import uuid

if __package__:
    from . import utm_upgrade as tool
else:
    import utm_upgrade as tool


@unittest.skipUnless(sys.platform == "darwin" and shutil.which("qemu-img"),
                     "requires macOS directory exchange and qemu-img")
class UpgradeTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()
        self.bundle = self.root / "Console.utm"
        self.archive = self.root / "Console.utm.console-upgrade"
        self.config = self.bundle / "config.plist"
        self.other = self.archive / "alternate.qcow2"
        self.disk = self.bundle / "Data/SwiftBSD.qcow2"
        self.disk.parent.mkdir(parents=True)
        self.vars = self.disk.parent / "efi_vars.fd"
        self.vars.write_bytes(b"initial EFI")
        settings = tool.console.utm.installer_configuration("amd64", "Console", installed=True, network=True)
        self.identity = settings["Information"]["UUID"]
        self.config.write_bytes(plistlib.dumps(settings))
        self.app = self.root / "app.efi"
        subprocess.run(["qemu-img", "create", "-q", "-f", "qcow2", self.disk, "2M"], check=True)
        self.initial = self.contents()
        for patch in (mock.patch.object(tool.profiles, "require_quit"),
                      mock.patch.object(tool.console.utm, "require_idle")):
            patch.start()
            self.addCleanup(patch.stop)
        upgrade = mock.patch.object(tool.console, "upgrade", side_effect=self.make_copy)
        self.upgrade = upgrade.start()
        self.addCleanup(upgrade.stop)

    def contents(self):
        return {p.name: p.read_bytes() for p in (self.disk, self.vars, self.config)}

    def make_copy(self, args):
        self.assertEqual(args.image, self.bundle)
        self.assertEqual(args.fs, "ufs")
        self.assertEqual(args.app, self.app)
        self.assertNotIn(self.bundle, args.output.parents)
        self.assertFalse(self.archive.exists())
        subprocess.run(["qemu-img", "create", "-q", "-f", "qcow2", args.output, "3M"], check=True)

    def test_rollback_and_resume_independent_changes(self):
        tool.switch(self.bundle, app=self.app, expect_uuid=self.identity)
        self.assertEqual(self.other.read_bytes(), self.initial[self.disk.name])
        self.assertNotEqual(self.disk.read_bytes(), self.other.read_bytes())
        self.assertEqual(self.config.read_bytes(), self.initial["config.plist"])
        self.assertEqual(self.vars.read_bytes(), b"initial EFI")
        subprocess.run(["qemu-img", "resize", "-q", "-f", "qcow2", self.disk, "4M"], check=True)
        self.vars.write_bytes(b"changed EFI")
        updated = self.contents()
        tool.switch(self.bundle, restore=True)
        self.assertEqual(self.disk.read_bytes(), self.initial[self.disk.name])
        self.assertEqual(self.vars.read_bytes(), b"changed EFI")
        subprocess.run(["qemu-img", "resize", "-q", "-f", "qcow2", self.disk, "5M"], check=True)
        original = self.contents()
        tool.switch(self.bundle)
        self.assertEqual(self.contents(), updated)
        tool.switch(self.bundle, restore=True)
        self.assertEqual(self.contents(), original)
        self.upgrade.assert_called_once()

    def test_console_rollback_after_pairing_rejects_the_desktop_disk(self):
        tool.switch(self.bundle, app=self.app)
        updated = self.disk.read_bytes()
        profiles = self.root / "Console.utm.swiftbsd"
        profiles.mkdir()
        console = profiles / "saved.qcow2"
        self.disk.rename(console)
        subprocess.run(["qemu-img", "create", "-q", "-f", "qcow2", self.disk, "8M"], check=True)
        with self.assertRaisesRegex(ValueError, "VM changed"):
            tool.switch(self.bundle, restore=True)
        self.disk.rename(profiles / "desktop.qcow2")
        console.rename(self.disk)
        tool.switch(self.bundle, restore=True)
        self.assertEqual(self.disk.read_bytes(), self.initial[self.disk.name])
        tool.switch(self.bundle)
        self.assertEqual(self.disk.read_bytes(), updated)

    def test_growth_only_on_an_upgrade(self):
        for restore in (True, False):
            with self.assertRaisesRegex(ValueError, "requires --app"):
                tool.switch(self.bundle, min_disk_gib=12, restore=restore)
        self.upgrade.assert_not_called()
        tool.switch(self.bundle, app=self.app, min_disk_gib=12)
        self.assertEqual(self.upgrade.call_args.args[0].min_disk_gib, 12)
        self.assertEqual(self.other.read_bytes(), self.initial[self.disk.name])

    def test_tagged_upgrade_keeps_older_backup_and_checks_switch_order(self):
        tool.switch(self.bundle, app=self.app)
        subprocess.run(["qemu-img", "resize", "-q", "-f", "qcow2", self.disk, "4M"], check=True)
        prior = self.contents()
        tag = "startx1"
        tagged = self.root / "Console.utm.console-upgrade-startx1" / "alternate.qcow2"
        with mock.patch.object(self, "archive", tagged.parent):
            tool.switch(self.bundle, app=self.app, backup_tag=tag)
        latest = self.contents()
        self.assertNotEqual(prior, latest)
        self.assertEqual(self.other.read_bytes(), self.initial[self.disk.name])
        self.assertEqual(tagged.read_bytes(), prior[self.disk.name])
        with self.assertRaisesRegex(ValueError, "already exists"):
            tool.switch(self.bundle, app=self.app, backup_tag=tag)
        with self.assertRaisesRegex(ValueError, "VM changed"):
            tool.switch(self.bundle, restore=True)
        self.assertEqual(self.contents(), latest)
        tool.switch(self.bundle, restore=True, backup_tag=tag)
        self.assertEqual(self.contents(), prior)
        tool.switch(self.bundle, restore=True)
        self.assertEqual(self.contents(), self.initial)
        with self.assertRaisesRegex(ValueError, "VM changed"):
            tool.switch(self.bundle, backup_tag=tag)
        tool.switch(self.bundle)
        self.assertEqual(self.contents(), prior)
        tool.switch(self.bundle, backup_tag=tag)
        self.assertEqual(self.contents(), latest)

    def test_invalid_backup_tags_leave_the_vm_alone(self):
        for tag in ("", ".", "..", "/tmp", "../disk", "x.y", "-a", "a\n", "ß", "A", "a" * 33):
            with self.subTest(tag=tag), self.assertRaisesRegex(ValueError, "backup-tag"):
                tool.switch(self.bundle, app=self.app, backup_tag=tag)
        self.upgrade.assert_not_called()
        self.assertEqual(self.contents(), self.initial)

    def test_failure_before_publish_and_retry_after_failed_exchange(self):
        with mock.patch.object(tool.console, "upgrade", side_effect=RuntimeError("login failed")):
            with self.assertRaisesRegex(RuntimeError, "login failed"):
                tool.switch(self.bundle, app=self.app)
        self.assertFalse(self.archive.exists())
        self.assertEqual(self.contents(), self.initial)
        rename = tool.profiles.rename

        def fail_swap(src, dst, flags):
            if flags == tool.profiles.SWAP:
                raise OSError("interrupted")
            rename(src, dst, flags)

        with mock.patch.object(tool.profiles, "rename", side_effect=fail_swap):
            with self.assertRaisesRegex(OSError, "interrupted"):
                tool.switch(self.bundle, app=self.app)
        self.assertEqual(self.contents(), self.initial)
        self.assertTrue(self.other.is_file())
        tool.switch(self.bundle)
        tool.switch(self.bundle, restore=True)
        self.assertEqual(self.contents(), self.initial)

    def test_reject_active_and_wrong_machine(self):
        with mock.patch.object(tool.profiles, "require_quit", side_effect=ValueError("running")):
            with self.assertRaisesRegex(ValueError, "running"):
                tool.switch(self.bundle, app=self.app)
        with self.assertRaisesRegex(ValueError, "different UTM"):
            tool.switch(self.bundle, app=self.app, expect_uuid=uuid.uuid4())
        with mock.patch.object(tool.console.utm, "require_idle", side_effect=ValueError("busy")):
            with self.assertRaisesRegex(ValueError, "busy"):
                tool.switch(self.bundle, app=self.app)
        self.upgrade.assert_not_called()
        self.assertFalse(self.archive.exists())
        self.assertEqual(self.contents(), self.initial)

    def test_refuse_modified_backup_or_second_import(self):
        tool.switch(self.bundle, app=self.app)
        updated = self.contents()
        with self.assertRaisesRegex(ValueError, "already exists"):
            tool.switch(self.bundle, app=self.app)
        with self.assertRaisesRegex(ValueError, "already selected"):
            tool.switch(self.bundle)
        self.other.write_bytes(b"unrelated disk")
        with self.assertRaisesRegex(ValueError, "Saved disk changed"):
            tool.switch(self.bundle, restore=True)
        self.assertEqual(self.contents(), updated)
        self.assertEqual(self.other.read_bytes(), b"unrelated disk")

    def test_change_during_upgrade_never_published(self):
        def race(args):
            self.make_copy(args)
            self.vars.write_bytes(b"changed EFI")
        self.upgrade.side_effect = race
        with self.assertRaisesRegex(ValueError, "original VM changed"):
            tool.switch(self.bundle, app=self.app)
        self.assertFalse(self.archive.exists())
        self.assertEqual(self.disk.read_bytes(), self.initial[self.disk.name])

    def test_refuse_existing_desktop_profiles_or_saved_vm(self):
        profiles = self.root / "Console.utm.swiftbsd"
        profiles.mkdir()
        with self.assertRaisesRegex(ValueError, "paired Xfce"):
            tool.switch(self.bundle, app=self.app)
        profiles.rmdir()
        subprocess.run(["qemu-img", "snapshot", "-c", "saved", self.disk], check=True)
        with self.assertRaisesRegex(ValueError, "snapshots"):
            tool.switch(self.bundle, app=self.app)
        self.upgrade.assert_not_called()
        self.assertFalse(self.archive.exists())


if __name__ == "__main__":
    unittest.main()
