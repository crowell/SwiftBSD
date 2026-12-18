"""Offline checks for zfs_checkpoint.py input validation and private publication."""
from argparse import Namespace
from contextlib import redirect_stdout
import io
import os
from pathlib import Path
import shutil
import stat
import struct
import tarfile
import tempfile
import unittest
from unittest.mock import patch

if __package__:
    from . import zfs_checkpoint as tool
else:
    import zfs_checkpoint as tool


def qcow2(*, backing=0, length=0, features=0, extension=0):
    data = bytearray(512)
    struct.pack_into(">4sIQII", data, 0, b"QFI\xfb", 3, backing, length, 9)
    struct.pack_into(">Q", data, 72, features)
    struct.pack_into(">II", data, 100, 104, extension)
    return bytes(data)


class CheckpointTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()
        self.image = self.root / "old.raw"
        self.data = bytes(510) + b"\x55\xaaEFI PART" + bytes(512)
        self.image.write_bytes(self.data)
        self.output = self.root / "new.raw"
        self.args = Namespace(image=self.image, output=self.output, arch="arm64", accel="tcg", fetch=False)
        self.old = tool.Pool(534528, 7852032, 356, 441, 88, 69, 0, 0, 8191)
        self.fresh = self.old._replace(txg=93, writable=1, remaining=12287, capacity=12287)

    def test_rejects_special_inputs_before_starting_tools(self):
        fifo, link = self.root / "fifo.raw", self.root / "symlink.raw"
        os.mkfifo(fifo)
        link.symlink_to(self.image)
        with patch.object(tool.subprocess, "run") as runner:
            for candidate in (fifo, link, self.root, Path("/dev/null")):
                self.args.image = candidate
                with self.assertRaises(ValueError):
                    tool.checkpoint(self.args)
            runner.assert_not_called()

    def test_standalone_only(self):
        self.args.image = self.root / "source.qcow2"
        self.args.image.write_bytes(qcow2())
        tool.standalone(self.args.image, "qcow2")
        with patch.object(tool.subprocess, "run") as runner:
            for data in (qcow2(backing=512), qcow2(length=12), qcow2(features=4),
                         qcow2(extension=0x44415441), qcow2()[:80], self.data, bytes(1024)):
                self.args.image.write_bytes(data)
                with self.assertRaises(ValueError):
                    tool.checkpoint(self.args)
            runner.assert_not_called()

    def test_rejects_existing_output_and_dangling_link(self):
        dangling = self.root / "dangling.raw"
        dangling.symlink_to("missing")
        with patch.object(tool, "stage") as stage:
            for path in (dangling, self.image):
                self.args.output = path
                with self.assertRaises(FileExistsError):
                    tool.checkpoint(self.args)
            stage.assert_not_called()
        self.assertEqual(self.image.read_bytes(), self.data)
        self.assertTrue(dangling.is_symlink())

    def test_guest_receives_only_partition_on_private_disk(self):
        disk = self.root / "private.raw"
        media = self.root / "installer.img"
        media.touch()

        def run(arch, argv, log, **kwargs):
            self.assertEqual(arch, "arm64")
            self.assertEqual(argv[-2:], ["-drive", f"file={disk},format=raw,if=virtio,"
                                          "offset=273678336,size=4020240384"])
            self.assertNotIn(str(self.image), str(argv))
            self.assertEqual(argv[argv.index("-nic") + 1], "none")
            return b"SWIFTBSD-CHECKPOINT-OK\nREFERENCE-DONE\n"

        with patch.object(tool, "runtime", return_value=("qemu", self.root, "tcg")), \
             patch.object(tool.REFERENCE, "CACHE", self.root), \
             patch.object(tool.REFERENCE, "media", return_value=media), \
             patch.object(tool.REFERENCE, "run", side_effect=run):
            with self.assertRaisesRegex(RuntimeError, "verification failed"):
                tool.replay(self.args, disk, self.root, self.old)
        with tarfile.open(self.root / "payload.tar") as archive:
            script = archive.extractfile("run.sh").read().decode("ascii")
            for item in ("zpool import -N -R /mnt zroot", "zpool scrub -w zroot", 'fsync "$tmp"',
                         "zpool export zroot", "zdb -e -bc zroot", "SWIFTBSD-CHECKPOINT-OK"):
                self.assertIn(item, script)
            self.assertNotIn("zpool import -f", script)

    def test_renewal_requires_identity_txg_and_writable_empty_log(self):
        tool.verify_pool(self.old, self.fresh)
        for field in self.fresh._fields:
            value = {"txg": self.old.txg, "writable": 0, "remaining": 12286}.get(field, 1)
            with self.subTest(field=field), self.assertRaises(RuntimeError):
                tool.verify_pool(self.old, self.fresh._replace(**{field: value}))

    def publish(self, after, race=False):
        def convert(argv, check):
            self.assertTrue(check)
            self.assertEqual(argv[:6], ["qemu-img", "convert", "-f", "raw", "-O", "raw"])
            self.assertNotIn(self.image, argv)
            self.assertNotIn(self.output, argv)
            shutil.copyfile(argv[-2], argv[-1])

        def replay(args, disk, work, pool):
            self.assertEqual(pool, self.old)
            self.assertNotEqual(disk, self.output)
            self.assertEqual(disk.parent, work)
            self.assertFalse(os.path.samefile(self.image, disk))
            self.assertEqual(disk.read_bytes(), self.data)
            disk.write_bytes(b"renewed")
            if race:
                self.output.write_bytes(b"racer")

        with patch.object(tool.subprocess, "run", side_effect=convert), \
             patch.object(tool, "build_probe", return_value="inspect"), \
             patch.object(tool, "inspect", side_effect=[self.old, after]), \
             patch.object(tool, "replay", side_effect=replay), redirect_stdout(io.StringIO()):
            tool.checkpoint(self.args)

    def test_status_uses_a_private_copy_without_replay(self):
        self.args.output = None
        def convert(argv, check):
            self.assertNotIn(self.image, argv)
            shutil.copyfile(argv[-2], argv[-1])

        for pool, expected in ((self.fresh, "12287 of 12287"),
                               (self.fresh._replace(remaining=7), "7 of 12287"),
                               (self.fresh._replace(writable=0, remaining=0), "Read-only")):
            result = io.StringIO()
            with patch.object(tool.subprocess, "run", side_effect=convert), \
                 patch.object(tool, "build_probe", return_value="inspect"), \
                 patch.object(tool, "inspect", return_value=pool), \
                 patch.object(tool, "replay") as replay, redirect_stdout(result):
                tool.checkpoint(self.args)
                replay.assert_not_called()
            self.assertIn(expected, result.getvalue())
            self.assertEqual(self.image.read_bytes(), self.data)
            self.assertEqual(list(self.root.iterdir()), [self.image])

    def test_atomic_publication(self):
        self.publish(self.fresh)
        self.assertEqual(self.output.read_bytes(), b"renewed")
        self.assertEqual(stat.S_IMODE(self.output.stat().st_mode), 0o600)
        self.assertEqual(self.image.read_bytes(), self.data)

    def test_no_publication_on_failed_verification(self):
        with self.assertRaises(RuntimeError):
            self.publish(self.old)
        self.assertFalse(self.output.exists())
        self.assertEqual(list(self.root.iterdir()), [self.image])

    def test_concurrent_creation_wins(self):
        with self.assertRaises(FileExistsError):
            self.publish(self.fresh, race=True)
        self.assertEqual(self.output.read_bytes(), b"racer")
        self.assertEqual(self.image.read_bytes(), self.data)


if __name__ == "__main__":
    unittest.main()
