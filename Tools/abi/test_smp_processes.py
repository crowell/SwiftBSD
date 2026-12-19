"""Validate complete SMP measurements and reject simulated parallelism from migration."""
import unittest

import smp_processes


SERIAL = """kern.clockrate: { hz = 100, tick = 10000, profhz = 100, stathz = 100 }
process SMP cpus=2
SMP parallel user processes
processes=1 pinned=0 wall-us=1000000 user-us=980000 mask=1
ticks 0 98 0 1 0 1
ticks 1 0 0 0 0 100
ticks 2 98 0 1 0 101
processes=2 pinned=0 wall-us=500000 user-us=900000 mask=3
ticks 0 46 0 1 0 3
ticks 1 44 0 0 0 6
ticks 2 90 0 1 0 9
processes=2 pinned=1 wall-us=600000 user-us=960000 mask=3
ticks 0 48 0 1 0 11
ticks 1 48 0 0 0 12
ticks 2 96 0 1 0 23
process SMP probe passed
"""


class ProcessSMPTests(unittest.TestCase):
    def test_complete(self):
        rows = smp_processes.results(SERIAL, 2, True)
        self.assertEqual(rows[1], (2, 0, 500000, 900000, 3, [46, 44]))
        stock = SERIAL.replace("SMP parallel user processes", "")
        self.assertEqual(smp_processes.results(stock, 2, False), rows)
        early = "SMP parallel user processes\n" + stock
        self.assertEqual(smp_processes.results(early, 2, True), rows)

    def test_issues(self):
        for old, new, error in (
            ("wall-us=500000", "wall-us=920000", "serialized"),
            ("SMP parallel user processes", "", "overlapping process"),
            ("process SMP cpus=2", "process SMP cpus=4", "CPU count"),
            ("probe passed", "probe failed", "incomplete"),
            ("960000 mask=3", "960000 mask=1", "CPU mask"),
            ("ticks 1 44", "ticks 1 2", "aggregate"),
            ("user-us=900000", "user-us=600000", "wait4"),
            ("ticks 2 90", "ticks 0 90", "CPU states"),
        ):
            with self.subTest(issue=error), self.assertRaisesRegex(ValueError, error):
                smp_processes.results(SERIAL.replace(old, new), 2, True)


if __name__ == "__main__":
    unittest.main()
