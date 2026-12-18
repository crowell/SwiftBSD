import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
import zipfile

import build
import install


class InstallerTests(unittest.TestCase):
    def setUp(self):
        work = tempfile.TemporaryDirectory()
        self.addCleanup(work.cleanup)
        self.base = Path(work.name).resolve()
        self.bundle = self.base / "Desktop.pyz"
        self.root = self.base / "Guest with spaces"
        kernel = self.base / "kernel"
        kernel.write_bytes(b"stand-in kernel")
        files = build.payload("arm64")
        for name in list(files):
            if name.startswith(".build"):
                files[name] = kernel
        build.package("arm64", "test", files, self.bundle)

    def run_app(self, app, *args, ok=True):
        result = subprocess.run([sys.executable, "-I", app, *args], cwd=self.base,
                                capture_output=True, text=True)
        self.assertEqual(result.returncode == 0, ok, (result.stdout, result.stderr))
        return result.stdout + result.stderr

    def test_install(self):
        self.run_app(self.bundle, self.root, "--disk-gib", "4")
        disk = self.root / "data.raw"
        self.assertEqual(disk.stat().st_size, 4 << 30)
        self.assertEqual(disk.stat().st_mode & 0o077, 0)
        executable = self.root / "swiftbsd"
        self.assertTrue(os.access(executable, os.X_OK))
        self.assertIn("Verified installed", self.run_app(executable, "--verify"))
        self.assertIn("Existing paths", self.run_app(self.bundle, self.root, ok=False))
        self.assertEqual(disk.stat().st_size, 4 << 30)
        kernel = self.root / build.targets("arm64")[0]
        kernel.chmod(0o600)
        kernel.write_bytes(b"changed")
        self.assertIn("file changed", self.run_app(executable, "--verify", ok=False))

    def test_uefi_install(self):
        disk = self.base / "efi"
        disk.write_bytes(b"stand-in firmware disk")
        bundle = self.base / "EFI.pyz"
        files = build.payload("arm64", disk)
        build.package("arm64", "test", files, bundle, "hvf")
        self.run_app(bundle, self.root)
        boot = self.root / "boot.raw"
        self.assertEqual(boot.read_bytes(), disk.read_bytes())
        self.assertFalse((self.root / ".build").exists())
        executable = self.root / "swiftbsd"
        self.assertIn("Verified installed", self.run_app(executable, "--verify"))
        help_text = self.run_app(executable, "--help")
        self.assertIn("--code", help_text)
        self.assertNotIn("--firefox", help_text)
        boot.chmod(0o600)
        boot.write_bytes(b"changed")
        self.assertIn("file changed", self.run_app(executable, "--verify", ok=False))

    def test_no_replace(self):
        self.root.symlink_to(self.base / "missing")
        self.run_app(self.bundle, self.root, ok=False)
        self.assertTrue(self.root.is_symlink())
        self.assertFalse(self.root.exists())
        self.run_app(self.bundle, self.base / "a,b", ok=False)
        self.run_app(self.bundle, self.base / "large", "--disk-gib", "65", ok=False)
        self.assertFalse((self.base / "large").exists())

    def test_digests_and_names(self):
        for name in ("swiftbsd", "../outside", "/dev/null", "/bogus", "dir//file"):
            with self.subTest(name=name), zipfile.ZipFile(self.bundle) as archive:
                with self.assertRaises(ValueError):
                    install.unpack(archive, self.base, {"sha256": {name: "0" * 64}})

    def test_inputs(self):
        for arch in ("arm64", "x86_64"):
            for name in build.payload(arch):
                self.assertNotIn(".local", name)
                self.assertFalse(name.endswith((".raw", ".log")))


if __name__ == "__main__":
    unittest.main()
