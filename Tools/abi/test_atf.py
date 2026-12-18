"""Validate case-level comparisons without requiring QEMU or release media."""
import contextlib
import csv
import io
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import atf


class AtfTests(unittest.TestCase):
    def setUp(self):
        self.names = atf.case_names()
        self.assertTrue({"mutex:mutexattr2", "getdirentries:getdirentries_einval",
                         "o_search:o_search_nord", "timerfd:timerfd__many_timers"} <= self.names)
        self.lines = {name: f"ATF {name} 0 passed" for name in self.names}
        self.lines["mutex:mutexattr2"] = "ATF mutex:mutexattr2 0 expected_failure: PR # 211802"
        self.lines["mknod:mknod_stat"] = ("ATF mknod:mknod_stat 0 expected_failure: "
                                           "mknod does not allow S_IFREG: detail")
        self.ufs = ("ATF getdirentries:getdirentries_einval 0 expected_failure: "
                    "incorrectly returns 0 instead of EINVAL on ufs: detail")

    def output(self):
        return ("boot messages\r\n" + "\r\n".join(self.lines.values()) +
                "\r\natf probe passed\r\n").encode()

    def test_matrix(self):
        with tempfile.TemporaryDirectory() as directory, patch.object(atf.reference, "CACHE", Path(directory)):
            for cpu in atf.TESTS:
                atf.record(cpu, "swiftbsd", self.output())
            self.lines["getdirentries:getdirentries_einval"] = self.ufs
            with self.assertRaisesRegex(ValueError, "Unexpected"):
                atf.results(self.output())
            for cpu in atf.TESTS:
                atf.record(cpu, "freebsd", self.output())
            with contextlib.redirect_stdout(io.StringIO()):
                atf.compare()
            self.lines["mutex:mutexattr2"] = "ATF mutex:mutexattr2 0 passed"
            atf.record("amd64", "freebsd", self.output())
            with self.assertRaisesRegex(ValueError, "Different"):
                atf.compare()

    def test_report_includes_arch_specific_gaps(self):
        with (tempfile.TemporaryDirectory() as directory,
              patch.object(atf.reference, "CACHE", Path(directory)),
              patch.object(atf, "CASES", {"one": "a"}),
              patch.object(atf, "UNPRIVILEGED", {}),
              contextlib.redirect_stdout(io.StringIO())):
            for cpu in atf.TESTS:
                extra = "ident: only_amd64\n" if cpu == "amd64" else ""
                (Path(directory) / f"atf-inventory-{cpu}.log").write_text(
                    f"LIST one\nident: a\n{extra}END-LIST\nATF-EXIT 0\n")
                for kernel in ("freebsd", "swiftbsd"):
                    atf.record(cpu, kernel, b"ATF one:a 0 passed\n")
            with atf.matrix().open(newline="") as stream:
                first, second = csv.DictReader(stream)
            self.assertEqual(first["freebsd arm64"], "passed")
            self.assertEqual(second["swiftbsd amd64"], "unselected")
            self.assertEqual(second["freebsd arm64"], "not_listed")
            atf.report("arm64", "swiftbsd").write_text('{"one:a":"failed","one:a":"passed"}')
            with self.assertRaisesRegex(ValueError, "Repeated ATF"):
                atf.compare()

    def test_missing_or_repeated(self):
        name, line = self.lines.popitem()
        with self.assertRaisesRegex(ValueError, "Missing"):
            atf.results(self.output())
        self.lines[name] = line
        with self.assertRaisesRegex(ValueError, "Repeated"):
            atf.results(self.output() + line.encode())

    def test_failure_is_not_an_expected_failure(self):
        for result in ("1 passed", "0 skipped: reason", "0 failed: problem",
                       "0 expected_failure: PR # 211802"):
            with self.subTest(result=result), self.assertRaises(ValueError):
                self.lines["o_search:o_search_nord"] = f"ATF o_search:o_search_nord {result}"
                atf.results(self.output())

    def test_inventory(self):
        with (patch.object(atf, "CASES", {"one": "a", "two": "b"}),
              patch.object(atf, "UNPRIVILEGED", {"two": "c"})):
            listing = (b"boot\r\nLIST one\r\nident: a\nident: other\nEND-LIST\n"
                       b"LIST two\nident: b\nident: c\nEND-LIST\n")
            self.assertEqual(atf.inventory(listing),
                             {"programs": 2, "listed": 4, "selected": 3, "unselected": ["one:other"]})
            for bad in (listing[:-10], listing + listing, listing.replace(b"ident: c", b"ident: b"),
                        listing.replace(b"ident: c", b"ident: d")):
                with self.assertRaises(ValueError):
                    atf.inventory(bad)

    def test_expected_failure_reasons(self):
        for name, reason in atf.KNOWN_FAILURES.items():
            with self.subTest(name=name):
                self.lines[name] = f"ATF {name} 0 expected_failure: {reason} detail"
                self.assertEqual(atf.results(self.output())[name], "expected_failure")
                self.lines[name] = f"ATF {name} 0 expected_failure: unrelated"
                with self.assertRaisesRegex(ValueError, "Unexpected ATF result"):
                    atf.results(self.output())
                self.lines[name] = f"ATF {name} 0 passed"

    def test_mknod_requires_the_upstream_reason(self):
        self.lines["mknod:mknod_stat"] = "ATF mknod:mknod_stat 0 expected_failure: device node error"
        with self.assertRaisesRegex(ValueError, "Unexpected ATF result"):
            atf.results(self.output())

    def test_driver(self):
        for ufs in (True, False):
            script = atf.driver("/tmp" if ufs else "/usr/bin", ufs=ufs).decode()
            cases = []
            for line in script.splitlines():
                if line.startswith("run "):
                    _, user, name, *tests = line.split()
                    for test in tests:
                        self.assertEqual(user == "nobody", test in atf.UNPRIVILEGED.get(name, "").split())
                        cases.append(f"{name}:{test}")
            self.assertCountEqual(cases, self.names)
            self.assertEqual(cases[-1], "procdesc:pdopenpid_capmode")
