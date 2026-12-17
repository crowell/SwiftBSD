"""Offline checks for the desktop bootstrap. No host tools or downloads needed."""
import contextlib
import hashlib
import io
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import Mock, patch

sys.dont_write_bytecode = True
import run
import session


class Runner(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()
        self.archive = self.root / ".build/base.txz"
        self.cache = self.root / ".build/xfce/aarch64"
        self.cache.mkdir(parents=True)
        (self.root / "Config").mkdir()
        for name in run.stage.BASE["SITE_FILES"]:
            (self.root / "Config" / name).touch()
        for mock in (patch.object(run, "ROOT", self.root),
                     patch.dict(run.stage.MACHINES, {"aarch64": (183, self.archive)}),
                     patch.object(run.platform, "system", return_value="Darwin"),
                     patch.object(run.platform, "machine", return_value="arm64")):
            mock.start()
            self.addCleanup(mock.stop)

    def test_quick_by_default_and_system_smoke(self):
        args = run.parse([])
        self.assertEqual(args.arch, "arm64")
        self.assertFalse(args.system or args.fetch or args.bootstrap_swift)
        args.accel = "hvf"
        build, launch = run.boot(args, "/a path/QEMU", "make")
        self.assertEqual(build, ["make", ".build/xfce-hvf.elf"])
        self.assertIn("/a path/QEMU", launch)
        self.assertIn("--hold", launch)
        self.assertIn("--xfce", launch)
        args = run.parse(["--arch", "x86_64", "--system", "--smoke"])
        build, launch = run.boot(args, "qemu", "make")
        self.assertEqual(build[-1], ".build/x86_64/XfceSystem.img")
        self.assertIn("--system", launch)
        self.assertNotIn("--hold", launch)
        self.assertNotIn("--data-disk", launch)

    def test_package_disks_and_build_targets(self):
        for arch, target in (("arm64", "xfce-packages-hvf.elf"), ("x86_64", "XfcePackages.img")):
            args = run.parse(["--packages", "--apps", "--arch", arch])
            args.accel = "hvf" if arch == "arm64" else "tcg"
            build, launch = run.boot(args, "qemu", "make")
            self.assertEqual(Path(build[-1]).name, target)
            self.assertIn("--packages", launch)
            self.assertIn("--system", launch)
            self.assertIn(str(self.root / ".local" / f"xfce-repo-{arch}.raw"), launch)
        with contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit):
            run.parse(["--include", "jq"])

    def test_quarterly_requires_package_profile(self):
        with contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit):
            run.parse(["--online", "--system"])
        for flags, online in [([], True), (["--online"], True), (["--local"], False),
                              (["--include", "zip"], False)]:
            args = run.parse(["--packages", "--apps", *flags])
            launch = run.boot(args, "qemu", "make")[1]
            self.assertEqual("--online" in launch, online)
            disk = "repo" if online else "pkg"
            self.assertIn(str(self.root / ".local" / f"xfce-{disk}-{args.arch}.raw"), launch)
        self.assertFalse(run.parse(["--packages", "--smoke"]).online)
        self.assertTrue(run.parse(["--packages", "--smoke", "--online"]).online)
        for invalid in (["--local"], ["--packages", "--online", "--local"],
                        ["--packages", "--online", "--include", "zip"]):
            with contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit):
                run.parse(invalid)

    def test_apps_with_and_without_a_window(self):
        for options in (["--apps"], ["--apps", "--system", "--smoke"]):
            args = run.parse(options)
            _, command = run.boot(args, "qemu", "make")
            self.assertIn("--apps", command)
            self.assertEqual("--hold" in command, not args.smoke)
            self.assertEqual("--system" in command, args.system)

    def test_wait_for_both_apps_to_paint(self):
        # The guest may already list both windows and the child shell while
        # QEMU is still showing only the browser.
        browser = b"\x14\x47\x63" * 60000 + b"\xf1\xf6\xfa" * 180000
        terminal = bytes(150000 * 3)
        console = Mock()
        console.session.deadline = float("inf")
        console.started = 0
        console.run.return_value = b"12 1 xfce4-terminal\n13 12 sh\n"
        empty = (browser + terminal).ljust(1024 * 768 * 3, b"\0")
        prompt = bytearray(empty)
        start = (460 * 1024 + 410) * 3
        prompt[start:start + 90] = b"\xff" * 90
        cursor = bytes(prompt)
        prompt[start:start + 90] = bytes(range(90))
        console.session.capture.side_effect = [browser, terminal, empty, cursor, bytes(prompt)]
        with patch.object(session, "windows"), contextlib.redirect_stdout(io.StringIO()):
            session.open_desktop_apps(console, self.root)
        self.assertEqual(console.session.capture.call_count, 5)
        self.assertEqual(console.until.call_count, 4)
        console.session.shot.replace.assert_called_once_with(self.root / "xfce-desktop.ppm")

    def test_interactive_data_disk(self):
        with patch.dict(run.os.environ, {"DATA_DISK": "my disk.raw"}):
            args = run.parse(["--system", "--apps"])
            _, command = run.boot(args, "qemu", "make")
            self.assertEqual(command[command.index("--data-disk") + 1], str(self.root / "my disk.raw"))
            disk = self.root / "second.raw"
            args = run.parse(["--system", "--data-disk", str(disk)])
            self.assertEqual(run.boot(args, "qemu", "make")[1][-1], str(disk))
            for options in ([], ["--system", "--apps", "--smoke"]):
                args = run.parse(options)
                self.assertNotIn("--data-disk", run.boot(args, "qemu", "make")[1])
            self.assertFalse(disk.exists())
            (self.root / ".local").symlink_to(self.cache)
            with self.assertRaises(run.Problem):
                run.parse(["--system", "--data-disk", ".local/data.raw"])
            disk.symlink_to(self.archive)
            for path in (str(disk), "bad,path", "", str(self.root)):
                with self.assertRaises(run.Problem):
                    run.parse(["--system", "--data-disk", path])
            with self.assertRaises(SystemExit), contextlib.redirect_stderr(io.StringIO()):
                run.parse(["--system", "--smoke", "--data-disk", "unused.raw"])

    def test_first_boot_requires_consent(self):
        with self.assertRaisesRegex(run.Problem, "--fetch"):
            run.volume(run.parse([]))
        fetch, stage = run.volume(run.parse(["--fetch"]))
        self.assertEqual(fetch, ["Tools/fetch-rescue.sh", "arm64"])
        self.assertEqual(stage[1:], ["Tools/desktop/stage.py", "arm64", "--xfce", "--image"])
        self.archive.write_bytes(b"wrong release")
        with self.assertRaisesRegex(run.Problem, "SHA-256"):
            run.volume(run.parse(["--fetch"]))
        self.assertEqual(self.archive.read_bytes(), b"wrong release")

    def test_cached_boot_and_offline_rebuild(self):
        self.archive.write_bytes(b"base")
        (self.cache / "packagesite.pkg").touch()
        with patch.dict(run.stage.BASE["ARCHIVES"], {hashlib.sha256(b"base").hexdigest(): 183}):
            stage, = run.volume(run.parse([]))
            self.assertIn("--offline", stage)
            image = self.cache / "xfce.img"
            header = run.stage.BASE["HEADER"]
            size = header.size + run.stage.BASE["ENTRY"].size + 1
            image.write_bytes(header.pack(b"SBF1", 183, size, 1, header.size, size - 1)
                              + bytes(size - header.size))
            self.assertEqual(run.volume(run.parse([])), [])
            image.write_bytes(b"truncated")
            self.assertIn("--offline", run.volume(run.parse([]))[0])

    def test_symlink_refusal(self):
        (self.cache / "xfce.img").symlink_to(self.root / "missing")
        with self.assertRaisesRegex(run.Problem, "symlink"):
            run.volume(run.parse(["--fetch"]))

    def test_accelerator_and_emulator(self):
        replies = {("-machine", "help"): "virt   QEMU ARM Virtual Machine",
                   ("-accel", "help"): "tcg hvf",
                   ("-display", "help"): "none cocoa",
                   ("-device", "help"): 'name "ramfb"\nname "virtio-keyboard-device"\n'
                   'name "virtio-rng-device"\nname "virtio-tablet-device"\nname "loader"'}
        with patch.object(run.shutil, "which", return_value="/bin/qemu"), \
             patch.object(run, "probe", side_effect=lambda _, *args: replies[args]):
            args = run.parse([])
            run.emulator(args)
            self.assertEqual(args.accel, "hvf")
            replies[("-accel", "help")] = "tcg"
            args = run.parse([])
            run.emulator(args)
            self.assertEqual(args.accel, "tcg")
            with self.assertRaisesRegex(run.Problem, "hvf"):
                run.emulator(run.parse(["--accel", "hvf"]))
            with self.assertRaisesRegex(run.Problem, "pc"):
                run.emulator(run.parse(["--arch", "x86_64"]))
            replies[("-display", "help")] = "none"
            with self.assertRaisesRegex(run.Problem, "headless"):
                run.emulator(run.parse([]))

    def test_doctor_never_installs(self):
        with patch.object(run.shutil, "which", return_value="/bin/tool"), \
             patch.object(run, "probe", return_value="GNU Make"), \
             patch.object(run, "emulator", return_value="/bin/qemu"), \
             patch.object(run.subprocess, "run") as execute, contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(run.main(["--doctor", "--fetch", "--bootstrap-swift"]), 0)
            execute.assert_not_called()
            self.assertFalse((self.root / ".tools").exists())


if __name__ == "__main__":
    unittest.main()
