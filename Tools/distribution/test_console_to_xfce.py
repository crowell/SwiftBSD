"""Offline checks for the native desktop converter. Never start a VM."""
from argparse import Namespace
from contextlib import redirect_stdout
import io
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest
from unittest.mock import patch

if __package__:
    from . import console_to_xfce as tool
else:
    import console_to_xfce as tool


class ConsoleToDesktop(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()
        self.source = self.root / "console.raw"
        self.source.write_bytes(bytes(510) + b"\x55\xaaEFI PART" + bytes(1024))
        self.seed = self.root / "factory.qcow2"
        self.seed.write_bytes(b"unexpected")
        self.out = self.root / "prepared.qcow2"
        self.receipt = self.root / "prepared.qcow2.sha256"
        self.args = Namespace(image=self.source, seed=self.seed, output=self.out)

    def test_check_label_loader_and_layout_before_copy(self):
        script = tool.script(123456)
        subprocess.run(["sh", "-n"], input=script.encode(), check=True)
        copy = script.index("cp -Rp")
        change = script.index('mv "$new" boot/loader.efi')
        for check in (*tool.CONSOLES, "ufs SwiftBSD_RW", "fsck_ufs -fn /dev/vtbd2p2",
                      'test ! -L boot/loader.efi', "mount -o ro,nosuid,noexec /dev/vtbd3p2",
                      "Existing desktop path", '"123456"'):
            self.assertLess(script.index(check), copy)
        self.assertLess(copy, change)
        self.assertLess(script.index("var/db/pkg/local.sqlite"), change)
        migrate = script.index('mv "$file" data/.swiftbsd/')
        for guard in ("accounts=etc/.swiftbsd-pw", 'test ! -L "$accounts"', "0:0:40700",
                      'test ! -L "$file"', "0:0:1", "Unexpected permissions on $name"):
            self.assertLess(script.index(guard), migrate)
        self.assertLess(migrate, script.index('rmdir "$accounts"'))
        self.assertLess(script.index('rmdir "$accounts"'), change)
        self.assertLess(script.index('cmp "/tmp/seed/$file"'), change)
        self.assertLess(change, script.index("umount /mnt"))
        self.assertLess(script.index("umount /mnt"), script.rindex("fsck_ufs -fn"))
        self.assertLess(script.rindex("fsck_ufs -fn"), script.index("SWIFTBSD-XFCE-COPY-OK"))
        self.assertEqual(script.count("fsck_ufs -fn"), 2)

    def test_protect_inputs_and_preexisting_files(self):
        self.receipt.symlink_to(self.root / "missing")
        for dest in (self.seed, self.out, self.source, self.root / "vm.utm/Data/foo.qcow2",
                     self.root / "output.raw"):
            self.args.output = dest
            with self.assertRaises((FileExistsError, ValueError)):
                tool.prepare(self.args)
        self.assertTrue(self.receipt.is_symlink())
        self.assertFalse(self.out.exists())

    def test_wrong_seed_stops_before_console_copy(self):
        with patch.object(tool, "stage", side_effect=shutil.copyfile) as copy, \
                patch.object(tool, "install") as install, redirect_stdout(io.StringIO()):
            with self.assertRaisesRegex(ValueError, "unmodified"):
                tool.prepare(self.args)
            self.assertEqual(copy.call_count, 1)
            self.assertEqual(copy.call_args.args[0], self.seed)
            install.assert_not_called()
        self.assertFalse(self.out.exists())

    @unittest.skipUnless(shutil.which("qemu-img"), "requires qemu-img")
    def test_private_copy_and_publication(self):
        subprocess.run(["qemu-img", "create", "-q", "-f", "qcow2", self.seed, "1M"], check=True)
        before = tool.sha256(self.source)
        original = tool.sha256(self.seed)
        with patch.object(tool, "SEED", original), patch.object(tool.console.utm, "require_idle"), \
                patch.object(tool, "install") as install, redirect_stdout(io.StringIO()):
            def write_copy(args, work, disk, seed):
                self.assertFalse(disk.samefile(self.source))
                self.assertFalse(seed.samefile(self.seed))
                self.assertEqual(tool.sha256(disk), before)
                self.assertEqual(tool.sha256(seed), original)
                self.assertEqual(work, disk.parent)
                self.assertFalse(self.out.exists())
                with disk.open("ab") as stream:
                    stream.write(b"xfce")

            install.side_effect = RuntimeError("fsck failed")
            with self.assertRaisesRegex(RuntimeError, "fsck"):
                tool.prepare(self.args)
            self.assertFalse(self.out.exists())
            self.assertFalse(self.receipt.exists())
            install.side_effect = write_copy
            tool.prepare(self.args)
            self.assertEqual(self.receipt.read_text(), f"{tool.sha256(self.out)}  {self.out.name}\n")
            self.assertEqual(self.out.stat().st_mode & 0o777, 0o600)
            self.assertEqual(tool.sha256(self.source), before)
            self.assertEqual(tool.sha256(self.seed), original)
            subprocess.run(["qemu-img", "snapshot", "-c", "saved", self.seed], check=True)
            with self.assertRaisesRegex(ValueError, "snapshots"):
                tool.stage(self.seed, self.root / "test.qcow2")


if __name__ == "__main__":
    unittest.main()
