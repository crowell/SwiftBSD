"""Offline checks for the amd64 and ARM64 console copy-and-upgrade workflow."""
from argparse import Namespace
from contextlib import redirect_stdout
import io
from pathlib import Path
import plistlib
import tarfile
import tempfile
import unittest
from unittest.mock import patch

if __package__:
    from . import upgrade_console as tool
else:
    import upgrade_console as tool


class UpgradeTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name).resolve()
        self.disk = self.root / "old.raw"
        self.data = bytes(510) + b"\x55\xaaEFI PART" + bytes(512)
        self.disk.write_bytes(self.data)
        self.output = self.root / "new.raw"
        self.args = Namespace(image=self.disk, fs="ufs", output=self.output,
                              app=self.root / "app.efi", manifest=self.root / "manifest",
                              previous_app=None)
        self.args.manifest.write_bytes(b"manifest")
        self.args.app.write_bytes(b"new manifest")

    def test_require_exact_single_release_manifest(self):
        with patch.object(tool, "RELEASE_MANIFEST", tool.digest(b"manifest")), \
                patch.object(tool.installer, "application", side_effect=lambda path, arch: path.read_bytes()):
            self.assertEqual(tool.kernel(self.args.app, b"manifest"), b"new manifest")
            for data, manifest in ((b"none", b"manifest"), (b"manifest manifest", b"manifest"),
                                   (b"other", b"other")):
                self.args.app.write_bytes(data)
                with self.assertRaises(ValueError):
                    tool.kernel(self.args.app, manifest)

    def test_helper_checks_prior_loader_before_replacing_and_exports_cleanly(self):
        for fs in ("ufs", "zfs"):
            path = self.root / (fs + ".tar")
            tool.payload(path, fs, 1024, tool.RELEASE_LOADERS, b"new loader")
            with tarfile.open(path) as archive:
                self.assertEqual(archive.extractfile("new.efi").read(), b"new loader")
                script = archive.extractfile("run.sh").read().decode()
            move = script.index('mv -f "$tmp" loader.efi')
            for token in (*tool.RELEASE_LOADERS, 'test ! -L loader.efi', tool.digest(b"new loader"), 'fsync "$tmp"'):
                self.assertLess(script.index(token), move)
            self.assertNotIn("zpool import -f", script)
            self.assertIn("cd /mnt\n" + tool.installer.CONSOLE_PKG + "\n" +
                          tool.installer.x11_defaults() + "\ncd /", script)
            self.assertLess(move, script.index(tool.installer.CONSOLE_PKG))
            self.assertNotIn("/boot/efi/", script)
            finish = "zpool export zroot" if fs == "zfs" else "umount /mnt"
            self.assertLess(move, script.index(finish))
            self.assertLess(script.index(finish), script.index("REFERENCE-DONE"))
            if fs == "ufs":
                self.assertEqual(script.count("fsck_ufs -fn"), 2)

    def test_custom_previous_loader_replaces_the_release_allowlist(self):
        prior = tool.digest(b"prior")
        dest = self.root / "custom.tar"
        tool.payload(dest, "ufs", 1024, (prior,), b"new")
        with tarfile.open(dest) as archive:
            script = archive.extractfile("run.sh").read().decode()
        self.assertIn(prior, script)
        self.assertLess(script.index(tool.digest(b"new")), script.index(prior))
        for release in tool.RELEASE_LOADERS:
            self.assertNotIn(release, script)

    def test_expand_only_small_ufs_copies_and_never_shrink(self):
        for fs, minimum in (("zfs", 12), ("ufs", 0), ("ufs", 65)):
            with self.assertRaises(ValueError):
                tool.expand_copy(self.disk, fs, minimum)
        self.assertFalse(tool.expand_copy(self.disk, "ufs", None))
        self.assertEqual(self.disk.read_bytes(), self.data)
        self.assertTrue(tool.expand_copy(self.disk, "ufs", 12))
        self.assertFalse(tool.expand_copy(self.disk, "ufs", 12))
        self.assertFalse(tool.expand_copy(self.disk, "ufs", 8))
        self.assertEqual(self.disk.stat().st_size, 12 << 30)
        with self.disk.open("rb") as file:
            self.assertEqual(file.read(len(self.data)), self.data)

    def test_expand_after_clean_unmount_and_then_recheck(self):
        path = self.root / "grow.tar"
        with self.assertRaises(ValueError):
            tool.payload(path, "zfs", 12 << 30, tool.RELEASE_LOADERS, b"new", grow=True)
        tool.payload(path, "ufs", 12 << 30, tool.RELEASE_LOADERS, b"new", grow=True)
        with tarfile.open(path) as archive:
            script = archive.extractfile("run.sh").read().decode()
        steps = ["umount /mnt", "fsck_ufs -fn", "gpart backup vtbd2", "gpart recover vtbd2",
                 "gpart resize -i 2 vtbd2", "growfs -y /dev/vtbd2p2", "fsck_ufs -fn", "REFERENCE-DONE"]
        position = 0
        for step in steps:
            position = script.index(step, position) + len(step)

    def test_refuse_existing_or_unsafe_paths(self):
        link = self.root / "link.raw"
        link.symlink_to(self.root / "missing")
        for output in (self.disk, link, self.root / "test.utm/Data/disk.raw", self.root / "new.img"):
            self.args.output = output
            with self.assertRaises((ValueError, FileExistsError)):
                tool.upgrade(self.args)
        self.assertEqual(self.disk.read_bytes(), self.data)
        self.assertTrue(link.is_symlink())

    def run_upgrade(self, *, race=False, fail=False):
        def replace(args, disk, work, previous, app):
            self.assertEqual(previous, tool.RELEASE_LOADERS)
            self.assertEqual(disk.parent, work)
            self.assertFalse(disk.samefile(self.disk))
            self.assertEqual(disk.read_bytes(), self.data)
            disk.write_bytes(b"updated")

        def verify(cpu, fs, qemu, firmware, disk, accel, login):
            self.assertEqual((cpu, fs, login), ("amd64", "ufs", True))
            self.assertFalse(self.output.exists())
            self.assertEqual(disk.read_bytes(), b"updated")
            if race:
                self.output.write_bytes(b"other writer")
            if fail:
                raise RuntimeError("unclean halt")

        with patch.object(tool, "kernel", return_value=b"new"), \
                patch.object(tool.utm, "require_idle") as idle, \
                patch.object(tool.images, "runtime", return_value=("qemu", "firmware", "tcg")), \
                patch.object(tool, "replace", side_effect=replace), \
                patch.object(tool.installer, "boot", side_effect=verify), redirect_stdout(io.StringIO()):
            tool.upgrade(self.args)
            self.assertEqual(idle.call_count, 2)

    def test_publish_only_after_success(self):
        self.run_upgrade()
        self.assertEqual(self.output.read_bytes(), b"updated")
        self.assertEqual(self.output.stat().st_mode & 0o777, 0o600)
        self.assertEqual(self.disk.read_bytes(), self.data)

    def test_arm64_requires_explicit_loaders_and_a_standalone_disk(self):
        self.args.arch = "arm64"
        prior = self.root / "old.efi"
        app = self.args.app
        for old, new, image in ((None, app, self.disk), (prior, None, self.disk),
                                (prior, app, self.root / "guest.utm")):
            self.args.previous_app, self.args.app, self.args.image = old, new, image
            with self.subTest(old=old, new=new, image=image), patch.object(tool.images, "stage") as stage:
                with self.assertRaisesRegex(ValueError, "ARM64"):
                    tool.upgrade(self.args)
                stage.assert_not_called()
        self.assertFalse(self.output.exists())

    def test_arm64_checks_both_manifests_and_requires_hvf_before_staging(self):
        self.args.arch = "arm64"
        self.args.previous_app = self.root / "old.efi"
        with patch.object(tool, "ARM_RELEASE_MANIFEST", tool.digest(b"manifest")), \
                patch.object(tool.installer, "application", side_effect=lambda path, arch: path.read_bytes()), \
                patch.object(tool.images, "runtime", return_value=("qemu", "firmware", "tcg")), \
                patch.object(tool.images, "stage") as stage:
            for old, new, error in ((b"old", b"new manifest", "manifest"),
                                    (b"old manifest", b"new manifest manifest", "manifest"),
                                    (b"old manifest", b"old manifest", "identical"),
                                    (b"old manifest", b"new manifest", "HVF")):
                self.args.previous_app.write_bytes(old)
                self.args.app.write_bytes(new)
                with self.subTest(old=old, new=new), self.assertRaisesRegex(ValueError, error):
                    tool.upgrade(self.args)
            stage.assert_not_called()
        self.assertFalse(self.output.exists())

    def test_arm64_cli_selects_manifest_prior_digest_and_verification_guest(self):
        old = self.root / "prior.efi"
        old.write_bytes(b"old manifest")

        def application(path, arch):
            self.assertEqual(arch, "arm64")
            return path.read_bytes()

        def replace(args, disk, work, previous, app):
            self.assertEqual(args.helper_arch, "amd64")
            self.assertEqual(previous, (tool.digest(old.read_bytes()),))
            self.assertEqual(app, self.args.app.read_bytes())
            self.assertFalse(disk.samefile(self.disk))
            disk.write_bytes(b"updated")

        def boot(cpu, fs, qemu, firmware, disk, accel, login):
            self.assertEqual((cpu, fs, accel, login), ("arm64", "ufs", "hvf", True))
            self.assertFalse(self.output.exists())
            self.assertEqual(disk.read_bytes(), b"updated")

        argv = ["upgrade_console.py", "--arch", "arm64", "--helper-arch", "amd64", "--fs", "ufs",
                str(self.disk), "--previous-app", str(old), "--app", str(self.args.app),
                "--output", str(self.output)]
        with patch.object(tool.sys, "argv", argv), patch.object(tool, "ARM_MANIFEST", self.args.manifest), \
                patch.object(tool, "ARM_RELEASE_MANIFEST", tool.digest(b"manifest")), \
                patch.object(tool.installer, "application", side_effect=application) as validate, \
                patch.object(tool.utm, "require_idle") as idle, \
                patch.object(tool.images, "runtime", return_value=("qemu", "firmware", "hvf")) as runtime, \
                patch.object(tool, "replace", side_effect=replace), \
                patch.object(tool.installer, "boot", side_effect=boot) as verify, redirect_stdout(io.StringIO()):
            tool.main()
            runtime.assert_called_once_with("arm64", firmware=tool.os.getenv("QEMU_FIRMWARE"))
            self.assertEqual(validate.call_count, 2)
            self.assertEqual(idle.call_count, 2)
            verify.assert_called_once()
        self.assertEqual(self.disk.read_bytes(), self.data)
        self.assertEqual(self.output.read_bytes(), b"updated")

    def test_utm_input_keeps_bundle_intact(self):
        bundle = self.root / "Virtual Machine.utm"
        data = bundle / "Data"
        data.mkdir(parents=True)
        self.disk = self.disk.rename(data / self.disk.name)
        config = tool.utm.installer_configuration("amd64", "Virtual Machine", installed=True)
        drive, = [d for d in config["Drive"] if d["ImageType"] == "Disk"]
        drive["ImageName"] = self.disk.name
        original = plistlib.dumps(config)
        (bundle / "config.plist").write_bytes(original)
        self.args.image = bundle
        self.run_upgrade()
        self.assertEqual(self.output.read_bytes(), b"updated")
        self.assertEqual(self.disk.read_bytes(), self.data)
        self.assertEqual((bundle / "config.plist").read_bytes(), original)

    def test_utm_refuses_multiple_disks_before_staging(self):
        bundle = self.root / "Ambiguous.utm"
        (bundle / "Data").mkdir(parents=True)
        config = tool.utm.installer_configuration("amd64", "Ambiguous", installed=True)
        config["Drive"].append({"ImageType": "Disk", "ImageName": "extra.qcow2"})
        (bundle / "config.plist").write_bytes(plistlib.dumps(config))
        self.args.image = bundle
        with patch.object(tool.images, "stage") as stage, self.assertRaises(ValueError):
            tool.upgrade(self.args)
        stage.assert_not_called()
        self.assertFalse(self.output.exists())

    def test_failed_boot_and_racing_destinations(self):
        with self.assertRaises(RuntimeError):
            self.run_upgrade(fail=True)
        self.assertFalse(self.output.exists())
        with self.assertRaises(FileExistsError):
            self.run_upgrade(race=True)
        self.assertEqual(self.output.read_bytes(), b"other writer")
        self.assertEqual(self.disk.read_bytes(), self.data)


if __name__ == "__main__":
    unittest.main()
