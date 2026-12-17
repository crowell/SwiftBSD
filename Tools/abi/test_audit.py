"""Run with python3 -B Tools/abi/test_audit.py. No checkout or network required."""
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

import audit
import gaps
import freebsd as fb

MASTER = """
; Fixture
#include <sys/param.h>
%%ABI_HEADERS%%
0 AUE_NULL SYSMUX { int syscall(int number, ...); }
1 AUE_EXIT STD|NORETURN {
    void _exit(
      int rval
    );
}
2 AUE_NULL COMPAT { int old(void); }
3-4 AUE_NULL RESERVED
5 AUE_NULL COMPAT14|CAPENABLED { int getgroups(int n, _Out_writes_(n) int *arr); }
6 AUE_NULL NOSTD { int module(void); }
7 AUE_NULL UNIMPL future
"""
HEADER = """
#define SYS_exit SYS__exit
#define SYS_syscall 0
#define SYS__exit 1
/* 2 is old */
#define SYS_freebsd14_getgroups 5
#define SYS_module 6
#define SYS_MAXSYSCALL 8
"""


class UpstreamTests(unittest.TestCase):
    def test_ranges_aliases_and_legacy(self):
        rows = fb.parse_master(MASTER)
        self.assertEqual(fb.check_header(HEADER, rows), {"exit": "_exit"})
        self.assertEqual([fb.category(row) for row in rows], [
            "native", "native", "legacy", "placeholder", "placeholder",
            "legacy", "native", "placeholder"])
        self.assertIsNone(fb.exported(rows[2]))
        self.assertEqual(fb.exported(rows[5]), "freebsd14_getgroups")

    def test_invalid_input(self):
        for damaged in (MASTER.replace("3-4", "2-4"), MASTER.replace("3-4", "3-3"),
                        MASTER.replace("3-4", "3-1000000"), MASTER.replace(");", ")"),
                        MASTER.replace("NOSTD", "UNKNOWN"), MASTER + "#ifdef ABI"):
            with self.assertRaises(ValueError):
                fb.parse_master(damaged)
        for damaged in (HEADER.replace(" 8", " 9"), HEADER.replace(" 6", " 1"),
                        HEADER.replace("freebsd14_", ""), HEADER.replace("SYS__exit", "SYS_bad", 1),
                        HEADER + "#define SYS_module 6", HEADER + "#define SYS_extra 1"):
            with self.assertRaises(ValueError):
                fb.check_header(damaged, fb.parse_master(MASTER))

    def test_changed_signatures_and_numbers(self):
        old = dict(slots=fb.parse_master(MASTER), aliases={})
        cosmetic = MASTER.replace("int *arr", " int*  arr").replace("AUE_EXIT", "AUE_NULL")
        self.assertEqual(old["slots"], fb.parse_master(cosmetic))
        changed = dict(slots=fb.parse_master(MASTER.replace("int rval", "long rval")), aliases={})
        self.assertEqual(fb.changes(old, changed)[0]["changed"], ["declaration"])
        changed["slots"][0], changed["slots"][1] = old["slots"][1], old["slots"][0]
        self.assertEqual([d["number"] for d in fb.changes(old, changed)], [0, 1])
        slots, _, alerts = audit.inventory(changed, old, {"arm64": {1: []}})
        self.assertEqual(slots[1]["status"]["arm64"], "review")
        self.assertTrue(alerts)

    def test_pinned_round_trip(self):
        text = (audit.HERE / "baseline.json").read_text()
        release, current = fb.unpin(text)
        self.assertEqual(fb.pin(release, current), text)
        self.assertEqual(len(release["slots"]), 606)
        self.assertEqual(release["slots"][599][0], "UNIMPL")
        self.assertEqual(fb.exported(current["slots"][599]), "kexec_load")
        self.assertEqual(fb.category(release["slots"][99]), "legacy")
        self.assertEqual(fb.category(current["slots"][99]), "placeholder")

    def test_offline_cli(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            for file, text in ((fb.MASTER, MASTER), (fb.HEADER, HEADER)):
                (root / file).parent.mkdir(parents=True)
                (root / file).write_text(text)
            command = [sys.executable, "-B", str(audit.HERE / "audit.py"), str(root), "--json"]
            output = subprocess.run(command + ["--check"], capture_output=True, text=True)
            self.assertEqual(output.returncode, 1, output.stderr)
            self.assertEqual(len(json.loads(output.stdout)["slots"]), 8)
            (root / fb.HEADER).write_text(HEADER.replace(" 8", " 7"))
            output = subprocess.run(command, capture_output=True, text=True)
            self.assertEqual(output.returncode, 2)
            self.assertIn("SYS_MAXSYSCALL", output.stderr)


class RoutingTests(unittest.TestCase):
    def test_nested_cases_are_not_routes(self):
        sample = """
    func call(_ r: UserFrame) {
        switch r.x8 {
        case 1, 3...5:
            switch r.x8 {
            case 99: break
            }
        case 7 where enabled: break
        }
    }
    func shouldBlock() {
        switch r.x8 {
        case 88: break
        }
    }
"""
        self.assertEqual([n for n, _, _ in audit.routes(sample, {"call"})], [1, 3, 4, 5, 7])
        with self.assertRaises(ValueError):
            list(audit.routes(sample.replace("3...5", "LIMIT"), {"call"}))

    def test_gap_markers(self):
        slots = [["STD", "syscall", None], ["STD", "exit", None]]
        log = (b"console[abi-gap 0x1 0x4e sh]\n[abi-gap 0x1 0x4e sh]\n"
               b"[abi-gap 0x1 0x4e xfce4-panel]\n[abi-gap 0x1 0x2d sh]\n"
               b"[abi-gap 0x1 0x4e control\x1b]\n[abi-gap 0x280 0x4e ignored]\n"
               b"[abi-gap 0x2 0x4e new]\n")
        self.assertEqual(gaps.observations(log, slots), [
            dict(number=1, name="exit", error="EOPNOTSUPP", programs=["sh"]),
            dict(number=1, name="exit", error="ENOSYS", programs=["sh", "xfce4-panel"]),
            dict(number=2, name="unknown", error="ENOSYS", programs=["new"]),
        ])

    def test_real_routes(self):
        release, _ = fb.unpin((audit.HERE / "baseline.json").read_text())
        routed = audit.dispatch(audit.HERE.parents[1] / "Kernel")
        slots, _, alerts = audit.inventory(release, release, routed)
        self.assertFalse(alerts)
        self.assertEqual(slots[17]["status"], {"amd64": "partial", "arm64": "absent"})
        for arch in audit.ARCHES:
            for number in (0, 1, 3, 59, 79, 165, 198, 340, 454, 477):
                self.assertEqual(slots[number]["status"][arch], "partial")
            for number in audit.DENIALS:
                self.assertEqual(slots[number]["status"][arch], "rejected")
            self.assertEqual(slots[599]["status"][arch], "excluded")


if __name__ == "__main__":
    unittest.main()
