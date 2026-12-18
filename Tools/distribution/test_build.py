"""Check the installer builder's host-specific test options without building a kernel."""
from contextlib import redirect_stderr, redirect_stdout
import io
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

import build


class BuildTests(unittest.TestCase):
    def check_launch(self, arch, mode, options):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory).resolve()
            image = root / "guest"
            image.write_bytes(b"test image")
            argv = ["build.py", "--arch", arch, "--output", str(root), "--test", *mode, *options]
            with patch.object(sys, "argv", argv), patch.object(build.run, "volume", return_value=[]), \
                    patch.object(build.shutil, "which", return_value="gmake"), \
                    patch.object(build, "payload", return_value={"guest": image}), \
                    patch.object(build, "subprocess") as commands, redirect_stdout(io.StringIO()):
                commands.check_output.side_effect = ["abc123\n", b""]
                build.main()
            make, install, launch, verify = commands.run.call_args_list
            trial = install.args[0][-1]
            self.assertEqual(launch.args[0], [trial / "swiftbsd", "--test", *options])
            self.assertEqual(verify.args[0], [trial / "swiftbsd", "--verify"])
            self.assertNotIn("cwd", launch.kwargs)
            self.assertTrue(launch.kwargs["check"])
            archive = next(root.glob("*.pyz")).read_bytes()
            for path in options[1::2]:
                self.assertNotIn(path, make.args[0])
                self.assertNotIn(path.encode(), archive)

    def test_direct(self):
        self.check_launch("arm64", [], [])
        self.check_launch("amd64", [], ["--qemu", "/opt/QEMU builds/qemu-system-x86_64"])

    def test_firmware(self):
        self.check_launch("arm64", ["--uefi", "tcg"], ["--code", "firmware/AAVMF CODE.fd"])
        self.check_launch("amd64", ["--uefi", "tcg"],
                          ["--qemu", "custom-qemu", "--code", "/usr/share/OVMF/OVMF_CODE_4M.fd",
                           "--variables", "/usr/share/OVMF/OVMF_VARS_4M.fd"])

    def test_reject_before_staging(self):
        for flags, expected in ((["--qemu", "emulator"], "requires --test"),
                                (["--test", "--code", "firmware"], "requires --uefi"),
                                (["--test", "--uefi", "tcg", "--variables", "vars"], "requires an amd64 guest"),
                                (["--test", "--qemu", ""], "nonempty path")):
            argv = ["build.py", "--arch", "arm64", *flags]
            with self.subTest(flags=flags), patch.object(sys, "argv", argv), \
                    patch.object(build.run, "volume") as stage, redirect_stderr(io.StringIO()) as errors:
                with self.assertRaises(SystemExit) as failure:
                    build.main()
                self.assertEqual(failure.exception.code, 2)
                self.assertIn(expected, errors.getvalue())
                stage.assert_not_called()


if __name__ == "__main__":
    unittest.main()
