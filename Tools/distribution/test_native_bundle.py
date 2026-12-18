import hashlib
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch

import native_bundle as bundle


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
            with self.assertRaises(FileExistsError):
                bundle.build(profiles, root)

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
