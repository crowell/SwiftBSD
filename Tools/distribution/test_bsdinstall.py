"""Offline tests for bsdinstall media preparation and publication."""
from argparse import Namespace
from contextlib import redirect_stdout
import hashlib
import io
import os
from pathlib import Path
import struct
import tarfile
import tempfile
import unittest
from unittest.mock import patch

import bsdinstall as installer


def pe(arch):
    data = bytearray(512)
    data[:2] = b"MZ"
    struct.pack_into("<I", data, 60, 64)
    struct.pack_into("<4sHH12xHHH", data, 64, b"PE\0\0", installer.MACHINE[arch], 1, 112, 2, 0x20b)
    struct.pack_into("<H", data, 64 + 24 + 68, 10)
    return bytes(data)


class InstallTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()
        self.app = self.root / "loader.efi"
        self.app.write_bytes(pe("amd64"))
        self.output = self.root / "new.raw"
        self.base = self.root / "base.txz"
        self.base.write_bytes(b"sample archive")

    def test_efi_machine_and_subsystem(self):
        for arch, other in (("amd64", "arm64"), ("arm64", "amd64")):
            self.app.write_bytes(pe(arch))
            self.assertEqual(installer.application(self.app, arch), pe(arch))
            with self.assertRaises(ValueError):
                installer.application(self.app, other)
            for damaged in (pe(arch)[:120], bytes(512), pe(arch)[:156] + bytes(356)):
                self.app.write_bytes(damaged)
                with self.assertRaises(ValueError):
                    installer.application(self.app, arch)

    def test_offline_base_must_match_pin(self):
        with patch.object(installer.reference, "BUILD", self.root):
            with self.assertRaisesRegex(ValueError, "SHA-256 mismatch"):
                installer.base_archive("arm64", False)
            with self.assertRaisesRegex(ValueError, "Missing"):
                installer.base_archive("amd64", False)

    def test_distributions(self):
        for arch, fs in (("amd64", "ufs"), ("arm64", "zfs")):
            bundle = self.root / "payload.tar"
            digest = hashlib.sha256(self.base.read_bytes()).hexdigest()
            installer.payload(bundle, arch, fs, self.base, digest, pe(arch))
            with tarfile.open(bundle, "r") as tar:
                self.assertEqual(tar.getnames(), ["dist/base.txz", "dist/swift.tar", "run.sh"])
                self.assertTrue(all(member.isfile() for member in tar))
                swift = tar.extractfile("dist/swift.tar").read()
                script = tar.extractfile("run.sh").read().decode("ascii")
            with tarfile.open(fileobj=io.BytesIO(swift), mode="r") as tar:
                self.assertEqual(tar.getnames(), ["boot/SwiftBSD.efi"])
                self.assertEqual(tar.extractfile("boot/SwiftBSD.efi").read(), pe(arch))
            self.assertIn(installer.PLAN[fs], script)
            self.assertIn("/usr/freebsd-dist/MANIFEST", script)
            self.assertIn("/boot/efi/efi/boot/" + installer.BOOT[arch], script)
            self.assertIn("swiftbsd-native > /etc/hostname", script)
            self.assertNotIn(str(self.root), script)
            for sha in (digest, hashlib.sha256(swift).hexdigest(), hashlib.sha256(pe(arch)).hexdigest()):
                self.assertIn(sha, script)
        with self.assertRaises(ValueError):
            installer.plan("amd64", "ufs", digest, "/dev/ada0")

    def test_reject_existing_output_and_dangling_link(self):
        self.output.symlink_to(self.root / "missing")
        for path in (self.output, self.root, self.app):
            with self.assertRaises(FileExistsError):
                installer.destination(path)
        self.assertTrue(self.output.is_symlink())
        self.assertFalse((self.root / "missing").exists())
        with self.assertRaises(ValueError):
            installer.destination(self.root / "dir,format=raw" / "image")

    def test_boot_is_read_only(self):
        for arch, fs, accel in (("amd64", "ufs", "tcg"), ("arm64", "zfs", "hvf")):
            with patch.object(installer.subprocess, "run") as run:
                installer.boot(arch, fs, "qemu", self.root, self.base, accel)
                argv = run.call_args.args[0]
                self.assertIn("--native-" + fs, argv)
                self.assertIn(f"file={self.base},format=raw,if=virtio,readonly=on", argv)
                self.assertEqual(argv[argv.index("-nic") + 1], "none")
                if arch == "arm64":
                    self.assertIn("virtio-rng-device", argv)

    def trial(self, after):
        args = Namespace(arch="amd64", fs="ufs", app=self.app, output=self.output, qemu="qemu",
                         fetch=False, accel="tcg", firmware=self.root, test=True, login=False)
        for name in ("edk2-x86_64-code.fd", "edk2-i386-vars.fd"):
            (self.root / name).touch()

        def guest(arch, command, log, **kwargs):
            disk = log.parent / "disk.raw"
            self.assertTrue(disk.is_file())
            self.assertEqual(disk.stat().st_size, installer.SIZE)
            self.assertFalse(os.path.lexists(self.output))
            self.assertEqual(command[-1], f"file={disk},format=raw,if=virtio")
            self.assertNotIn(str(self.output), " ".join(map(str, command)))
            with disk.open("r+b") as target:
                target.seek(512)
                target.write(b"EFI PART")
                target.seek(512 + 72)
                target.write(struct.pack("<QII", 2, 128, 128))
                for i, name in enumerate(("efi", "ufs")):
                    target.seek(1024 + i * 128)
                    target.write(installer.PARTITION[name].bytes_le)
            return b"SWIFTBSD-PAYLOAD-OK\nSWIFTBSD-INSTALL-OK\n"

        with patch.object(installer.shutil, "which", return_value="qemu"), \
                patch.object(installer, "base_archive", return_value=(self.base, "0" * 64)), \
                patch.object(installer.reference, "CACHE", self.root), \
                patch.object(installer.reference, "media", return_value=self.base), \
                patch.object(installer.reference, "run", side_effect=guest), \
                patch.object(installer, "boot", side_effect=after), redirect_stdout(io.StringIO()):
            installer.install(args)

    def test_publish_after_checks(self):
        self.trial(lambda *args: self.assertFalse(self.output.exists()))
        self.assertEqual(self.output.stat().st_size, installer.SIZE)
        with self.assertRaisesRegex(RuntimeError, "partitions"):
            installer.check_install(self.output, "zfs", b"SWIFTBSD-PAYLOAD-OK\nSWIFTBSD-INSTALL-OK\n")
        with self.assertRaisesRegex(RuntimeError, "completion"):
            installer.check_install(self.output, "ufs", b"SWIFTBSD-PAYLOAD-OK\n")

    def test_failed_test_discards_private_disk(self):
        with self.assertRaisesRegex(RuntimeError, "boot failed"):
            self.trial(RuntimeError("boot failed"))
        self.assertFalse(self.output.exists())
        self.assertFalse(list(self.root.glob(".bsdinstall-*")))

    def test_late_file_creation_is_never_overwritten(self):
        with self.assertRaises(FileExistsError):
            self.trial(lambda *args: self.output.write_bytes(b"keep me"))
        self.assertEqual(self.output.read_bytes(), b"keep me")


if __name__ == "__main__":
    unittest.main()
