import fcntl
import json
import os
from pathlib import Path
import runpy
import struct
import subprocess
import sys
import tempfile
import unittest
from types import SimpleNamespace
from unittest.mock import patch
import zipfile
import zlib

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

    def test_double_click_launcher(self):
        self.run_app(self.bundle, self.root, "--disk-gib", "4")
        command = self.root / "SwiftBSD.command"
        result = subprocess.run([command, "--verify"], cwd=self.base,
                                capture_output=True, text=True, check=True)
        self.assertIn("Verified installed", result.stdout)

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
        direct = self.base / "migrated"
        self.run_app(self.bundle, direct, "--from-installation", self.root)
        self.assertEqual((direct / "data.raw").stat().st_size, 32 << 30)
        self.assertFalse((direct / "boot.raw").exists())
        boot.chmod(0o600)
        boot.write_bytes(b"changed")
        self.assertIn("file changed", self.run_app(executable, "--verify", ok=False))

    def test_migrate(self):
        self.run_app(self.bundle, self.root, "--disk-gib", "4")
        tool = runpy.run_path(str(build.TOOLS / "data-disk.py"))
        old = self.root / "data.raw"
        layout = tool["desktop_format"](4)
        # Store different file contents in both snapshots. The second
        # snapshot changes its absolute sector if we grow the disk.
        # Write this fixture on a new inode so even FreeBSD UFS has no
        # pending unlink from installation when we assert unchanged ctime.
        empty = old.rename(self.base / "empty.raw")
        with empty.open("rb") as stream:
            prefix = stream.read(1024)
            directory = bytearray(stream.read(1536) + bytes(512))
        with old.open("x+b") as stream:
            stream.truncate(layout.size)
            stream.write(prefix)
            for start, generation in zip(layout.starts, (5, 4)):
                content = f"kept-{generation}".encode()
                digest = zlib.crc32(struct.pack("<I", zlib.crc32(content)))
                struct.pack_into("<BBB5x6Q", directory, 1536, 8, 0, 0, 0o644, 0, 0, len(content), digest, 5)
                directory[1600:1608] = b"keep.txt"
                stream.seek((start + 1 + layout.slots) * 512 + 5 * 65536)
                stream.write(content)
                tool["publish"](stream, start, layout, generation, directory)
        before = old.stat()
        files = set(self.root.iterdir())
        for size, extra in [(4, []), (6, ["--disk-gib", "6"])]:
            target = self.base / f"new build {size}"
            self.run_app(self.bundle, target, "--from-installation", self.root, *extra)
            copy = target / "data.raw"
            self.assertFalse(copy.samefile(old))
            self.assertEqual(copy.stat().st_size, size << 30)
            self.assertLess(copy.stat().st_blocks * 512, 1 << 20)
            with tool["checked"](copy, layout) as (stream, actual, banks, _):
                self.assertEqual(banks, [5, 4])
                for start, generation in zip(actual.starts, banks):
                    stream.seek((start + 1 + actual.slots) * 512 + 5 * 65536)
                    self.assertEqual(stream.read(6), f"kept-{generation}".encode())
            self.run_app(target / "swiftbsd", "--verify")
        self.assertEqual(old.stat().st_mtime_ns, before.st_mtime_ns)
        self.assertEqual(old.stat().st_ctime_ns, before.st_ctime_ns)
        self.assertEqual(set(self.root.iterdir()), files)

    def test_migration_delayed_ctime(self):
        tool = runpy.run_path(str(build.TOOLS / "data-disk.py"))
        source = self.base / "source.raw"
        layout = tool["desktop_format"](4)
        tool["prepare"](source, layout)
        info = source.lstat()
        baseline = {k: getattr(info, k) for k in dir(info) if k.startswith("st_")}
        lstat = Path.lstat
        fsync = os.fsync

        def stat(path):
            if path != source:
                return lstat(path)
            view = SimpleNamespace(**baseline)
            if copies:
                view.st_ctime_ns += copies if change == "repeat" else 1
                if change == "write":
                    view.st_mtime_ns += 1
                if change == "chmod":
                    view.st_mode ^= 0o100
            return view

        def flush(fd):
            nonlocal copies
            fsync(fd)
            copies += 1

        for system, change, attempts, success in (
                ("freebsd15", "once", 2, True), ("freebsd15", "repeat", 2, False),
                ("freebsd15", "write", 1, False), ("freebsd15", "chmod", 1, False),
                ("linux", "once", 1, False)):
            target = self.base / (system + "-" + change)
            copies = 0
            with self.subTest(system=system, change=change), patch.object(sys, "platform", system), \
                    patch.object(Path, "lstat", stat), patch.object(os, "fsync", flush):
                if success:
                    tool["expand"](source, target, layout)
                    tool["verify"](target, layout)
                else:
                    with self.assertRaisesRegex(SystemExit, "Source changed"):
                        tool["expand"](source, target, layout)
                    self.assertFalse(target.exists())
                self.assertEqual(copies, attempts)

    def test_migration_lock(self):
        self.run_app(self.bundle, self.root, "--disk-gib", "4")
        target = self.base / "new"
        with (self.root / ".running").open("a") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            self.assertIn("running", self.run_app(self.bundle, target, "--from-installation", self.root, ok=False))
        with install.stopped(self.root, target, "arm64"):
            self.assertIn("running", self.run_app(self.root / "swiftbsd", "--verify", ok=False))
        self.assertFalse(target.exists())

    def test_invalid_previous(self):
        self.run_app(self.bundle, self.root, "--disk-gib", "8")
        target = self.base / "new"

        def rejected(message, *options):
            result = self.run_app(self.bundle, target, "--from-installation", self.root, *options, ok=False)
            self.assertIn(message, result)
            self.assertFalse(target.exists())

        rejected("shrink", "--disk-gib", "4")
        manifest = self.root / "manifest.json"
        saved = manifest.read_bytes()
        manifest.write_text(json.dumps(dict(json.loads(saved), arch="x86_64")))
        rejected("arm64")
        manifest.write_bytes(saved)
        disk = self.root / "data.raw"
        for name in ("data.raw", "manifest.json", ".running", "swiftbsd"):
            path = self.root / name
            backup = self.base / name
            if path.exists():
                path.rename(backup)
            path.symlink_to(backup)
            rejected("regular" if name != "swiftbsd" else "Invalid")
            path.unlink()
            if backup.exists():
                backup.rename(path)
        alternate = self.base / "other"
        disk.rename(alternate)
        os.link(alternate, disk)
        rejected("regular")
        disk.unlink()
        os.mkfifo(disk)
        rejected("regular")
        disk.unlink()
        alternate.rename(disk)
        with disk.open("r+b") as stream:
            stream.seek(1024)
            stream.write(b"!")
        rejected("No intact")
        self.assertEqual(disk.stat().st_size, 8 << 30)
        launcher = self.root / "swiftbsd"
        launcher.chmod(0o600)
        launcher.write_bytes(b"changed")
        rejected("Checksum mismatch")

    def test_no_replace(self):
        self.root.symlink_to(self.base / "missing")
        self.run_app(self.bundle, self.root, ok=False)
        self.assertTrue(self.root.is_symlink())
        self.assertFalse(self.root.exists())
        self.run_app(self.bundle, self.base / "a,b", ok=False)
        self.run_app(self.bundle, self.base / "large", "--disk-gib", "65", ok=False)
        self.assertFalse((self.base / "large").exists())

    def test_digests_and_names(self):
        for name in ("swiftbsd", "../outside", "/dev/null", "/bogus", "dir//file", "data.raw", ".running"):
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
