"""Offline checks for architecture-matched sysctl inventory reporting."""
import contextlib
import io
from pathlib import Path
import tempfile
import unittest

import sysctl_coverage as inventory
import sysctls
import test_sysctls


class CoverageTests(unittest.TestCase):
    def test_classification(self):
        stock = {"vm.uma.zone with spaces": "node", "vm.uma.zone with spaces.free": "uint64_t",
                 "vm.umask": "integer", "dev.tty": "node", "devname": "string",
                 "kern.some": "", "net.test": "opaque"}
        swift = {"vm.umask": "integer", "devname": "integer", "kern.some": "integer",
                 "net.test": "", "hw.extra": "string"}
        report, gaps = inventory.classify(stock, swift)
        self.assertEqual(report["classes"]["All names"], {
            "same_type": 1, "different_type": 1, "missing": 3, "untyped": 2, "extra": 1})
        self.assertEqual(report["classes"]["Leaves outside UMA and dev"]["same_type"], 1)
        self.assertEqual(report["prefixes"]["vm.uma"]["missing"], 2)
        self.assertEqual(report["freebsd_types"]["node"]["missing"], 2)
        self.assertEqual(report["classes"]["Devices"]["missing"], 1)
        self.assertIn(("missing", "vm.uma.zone with spaces", "node", None), gaps)
        self.assertIn(("different_type", "devname", "string", "integer"), gaps)
        self.assertIn(("extra", "hw.extra", None, "string"), gaps)

    def test_matching_serial_reports_and_stale_tsv(self):
        with tempfile.TemporaryDirectory() as directory:
            logs = Path(directory)
            ref = logs / "stock"
            ref.mkdir()
            swift = test_sysctls.serial()
            marker = b"SHA256 (/sbin/sysctl) = " + b"a" * 64 + b"\r\n"
            stock = marker + swift.replace(b"EXIT-names-", b"kern.untyped\r\nEXIT-names-")
            stock = stock.replace(b"EXIT-extra0-", b"hw.model: string\r\nEXIT-extra0-")
            (ref / "sysctls-arm64-freebsd.log").write_bytes(stock)
            (logs / "sysctls-arm64-swiftbsd.log").write_bytes(swift)
            tsv = logs / "sysctls-arm64.tsv"
            example = test_sysctls.example()
            names, types = set(example["names"]), sysctls.fields(example["types"])
            with contextlib.redirect_stdout(io.StringIO()):
                sysctls.compare((names | {"kern.untyped"}, types, {}), (names, types, {}), tsv)
            report, gaps = inventory.load("arm64", logs, ref)
            self.assertEqual(gaps, [("missing", "kern.untyped", "", None)])
            self.assertEqual(report["missing_direct"], ["hw.model"])
            self.assertEqual(report["cpus"], 2)
            self.assertEqual(report["sysctl_sha256"], "a" * 64)
            tsv.write_text(tsv.read_text().replace("integer", "string", 1))
            with self.assertRaisesRegex(ValueError, "disagrees"):
                inventory.load("arm64", logs, ref)

    def test_priorities_follow_observed_gaps(self):
        def text(swift):
            summary, gaps = inventory.classify({"kern.proc.all": "opaque"}, swift)
            summary.update(cpus=1, missing_direct=[], sysctl_sha256="a" * 64, tsv_sha256="b" * 64)
            return inventory.render(dict.fromkeys(inventory.CPUS, summary),
                                    dict.fromkeys(inventory.CPUS, gaps))
        self.assertIn("Process tools", text({}))
        self.assertNotIn("Process tools", text({"kern.proc.all": "opaque"}))
        self.assertIn("type mismatch", text({"kern.proc.all": "integer"}))


if __name__ == "__main__":
    unittest.main()
