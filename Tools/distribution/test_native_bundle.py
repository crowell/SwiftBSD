import hashlib
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch

import native_bundle as bundle
import zfs_checkpoint


class NativeBundleTests(unittest.TestCase):
    def test_standalone_launchers(self):
        def convert(key, source, output, *, compress):
            self.assertTrue(compress)
            target = output / f"SwiftBSD-{key}.qcow2"
            target.write_bytes(b"test")
            return target

        with tempfile.TemporaryDirectory() as work, patch.object(bundle, "convert", convert):
            root = Path(work) / "bundle with spaces"
            profiles = dict.fromkeys(bundle.PROFILES, Path(__file__))
            bundle.build(profiles, root)
            for record in (root / "SHA256SUMS").read_text().splitlines():
                digest, filename = record.split("  ", 1)
                self.assertEqual(hashlib.sha256((root / filename).read_bytes()).hexdigest(), digest)
            for profile in profiles:
                arch, fs = profile.split("-")
                path = root / f"Start {arch} {fs.upper()}.command"
                self.assertIn(f"SwiftBSD-{profile}.qcow2", path.read_text())
                self.assertIn("hvf" if arch == "arm64" else "tcg", path.read_text())
                subprocess.run([path, "--help"], stdout=subprocess.DEVNULL, check=True)
                maintenance = root / f"Renew {arch} ZFS.command"
                if fs == "zfs":
                    self.assertIn(f"SwiftBSD-{profile}.qcow2", maintenance.read_text())
                    subprocess.run([maintenance, "--help"], stdout=subprocess.DEVNULL, check=True)
            for relative in bundle.ZFS_TOOLS:
                self.assertTrue((root / relative).is_file())
            subprocess.run(["python3", "-B", root / "Tools/distribution/zfs_checkpoint.py", "--help"],
                           stdout=subprocess.DEVNULL, check=True)
            with self.assertRaises(FileExistsError):
                bundle.build(profiles, root)

    def test_renewal_preserves_input_and_requires_success(self):
        with tempfile.TemporaryDirectory() as work:
            root = Path(work)
            original = root / "old.qcow2"
            original.write_bytes(b"unchanged")
            profiles = {"arm64-zfs": original}
            output = root / "new"

            def replay(args):
                self.assertEqual(args.arch, "arm64")
                self.assertEqual(args.image, original)
                self.assertTrue(args.fetch)
                args.output.write_bytes(b"replayed")

            def convert(key, source, dest, *, compress):
                self.assertFalse(compress)
                self.assertEqual(source.read_bytes(), b"replayed")
                disk = dest / f"SwiftBSD-{key}.qcow2"
                disk.write_bytes(b"new")
                return disk

            with patch.object(zfs_checkpoint, "checkpoint", side_effect=RuntimeError("scrub")):
                with self.assertRaisesRegex(RuntimeError, "scrub"):
                    bundle.renew_desktop(profiles, output, fetch=True, compress=False)
                self.assertFalse(output.exists())
            with patch.object(zfs_checkpoint, "checkpoint", side_effect=replay) as run, \
                 patch.object(bundle, "convert", convert):
                bundle.renew_desktop(profiles, output, fetch=True, compress=False)
                self.assertTrue((output / "Start arm64 ZFS.command").is_file())
                self.assertTrue((output / "Renew arm64 ZFS.command").is_file())
                self.assertEqual(original.read_bytes(), b"unchanged")
                with self.assertRaises(FileExistsError):
                    bundle.renew_desktop(profiles, output, fetch=True, compress=False)
                for invalid in ({}, {"amd64-ufs": original}, {**profiles, "amd64-zfs": original}):
                    with self.assertRaises(ValueError):
                        bundle.renew_desktop(invalid, output, fetch=True, compress=False)
                run.assert_called_once()

    def test_compression_choice_preserves_comparison(self):
        with tempfile.TemporaryDirectory() as work, patch.object(bundle.subprocess, "run") as command:
            root = Path(work)
            source = root / "root.raw"
            source.write_bytes(bytes(510) + b"\x55\xaaEFI PART" + bytes(504))
            for compress in (True, False):
                command.reset_mock()
                output = bundle.convert("arm64-ufs", source, root, compress=compress)
                create, check, compare = [call.args[0] for call in command.call_args_list]
                self.assertEqual("-c" in create, compress)
                self.assertEqual(check[1], "check")
                self.assertEqual(compare[1], "compare")
                self.assertEqual(compare[-2:], [source, output])

    def test_regular_gpt_inputs_only(self):
        with tempfile.TemporaryDirectory() as work, patch.object(bundle.subprocess, "run") as command:
            root = Path(work)
            invalid = root / "invalid"
            invalid.write_bytes(b"not a disk image")
            with self.assertRaises(ValueError):
                bundle.convert("arm64-ufs", invalid, root)
            command.assert_not_called()
