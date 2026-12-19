"""Regression checks for the top(1) serial transcript reader."""
import unittest

import top


def frame(threads):
    summary = ("3 threads:\nCPU 0: 0% user, 0% nice, 0% system, 0% interrupt, 100% idle\n"
               "CPU 1: 100% user, 0% nice, 0% system, 0% interrupt, 0% idle\n" if threads else
               "2 processes:\nCPU: 50% user, 0% nice, 0% system, 0% interrupt, 50% idle\n")
    rows = ("1002 root 1 0:03 99.9% hot-probe{burn}\n1001 root 0 0:00 0.1% hot-probe{wait}\n"
            if threads else "84 root 2 0:03 100% hot-probe\n")
    return ("last pid: 85;  load averages: 0.10, 0.01, 0.00\n" + summary +
            "Mem: 10M Active, 246M Free\n    WCPU COMMAND\n" + rows)


class TopTests(unittest.TestCase):
    def setUp(self):
        self.log = frame(False) * 3 + frame(True) * 3
        for view in ("2 processes:\nCPU:", "2 processes:\nCPU 1:", "3 threads:\nCPU 1:"):
            self.log += "\x1b[H\x1b[2J" + view + "\nWCPU COMMAND\nhot-probe{burn}\x1b[1;34H"
        self.log += "QUIT-OK"

    def test_workload(self):
        self.assertEqual(top.sample(self.log, 2, "84"), (50, 100))

    def test_failed_views(self):
        for old, new, expected in (
            ("1001 root", "1002 root", "distinct TIDs"),
            ("99.9% hot", "0.0% hot", "thread accounting"),
            ("0% system, 0% interrupt, 100% idle", "100% system, 0% interrupt, 0% idle", "CPU 0"),
            ("100% idle", "70% idle", "inconsistent CPU shares"),
            ("\x1b[1;34H", "", "timed refresh"),
            ("QUIT-OK", "", "quit"),
        ):
            with self.subTest(expected=expected), self.assertRaisesRegex(ValueError, expected):
                top.sample(self.log.replace(old, new), 2, "84")


if __name__ == "__main__":
    unittest.main()
