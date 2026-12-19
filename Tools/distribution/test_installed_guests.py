"""Offline checks for the installed package and ZFS guest harnesses."""
import hashlib
from pathlib import Path
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "Tests"))
import installed_packages
import installed_zfs


class InstalledGuestTests(unittest.TestCase):
    def test_crash_and_cold_digests(self):
        for size in (1, 3):
            expected = bytearray(b"A" * (size << 20))
            expected[65530:65543] = b"updated-block"
            self.assertEqual(installed_zfs.digest(size, False), hashlib.sha256(expected).hexdigest())
            expected[131071:] = b"cold\n"
            self.assertEqual(installed_zfs.digest(size, True), hashlib.sha256(expected).hexdigest())

    def install(self, packages=b"xorg\r\nxfce\r\nxfce4-terminal\r\n", owner=b"x11/xinit\r\n"):
        commands = []

        def run(line, timeout=30):
            commands.append(line)
            if line.startswith("pkg query"):
                return packages
            if line.startswith("pkg which"):
                return owner
            return b"install transcript"

        self.assertEqual(installed_packages.desktop(run), b"install transcript")
        return commands

    def test_desktop_installs_without_starting_x(self):
        commands = self.install()
        self.assertEqual(commands[0], "pkg install -y xorg xfce")
        self.assertIn("pkg which -qo /usr/local/bin/startx", commands)
        self.assertTrue(any(line.startswith("test -x ") and "xfce4-terminal" in line for line in commands))
        self.assertFalse(any(line.startswith(("startx", "startxfce4")) for line in commands))

    def test_unregistered_terminal(self):
        with self.assertRaisesRegex(RuntimeError, "registration"):
            self.install(packages=b"pkg query '%n' xorg xfce xfce4-terminal\nxorg\nxfce\n")

    def test_incorrect_startx_owner(self):
        with self.assertRaisesRegex(RuntimeError, "xinit"):
            self.install(owner=b"x11/xinit-extra\n")


if __name__ == "__main__":
    unittest.main()
