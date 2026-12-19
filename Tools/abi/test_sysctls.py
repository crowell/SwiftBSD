"""Regression checks for sysctl(8) serial output and metadata."""
import unittest

import sysctls


def example():
    names = list(sysctls.CORE)
    typed = [f"{name}: {kind}" for name, kind in sysctls.CORE.items()]
    values = [f"{name}: {value}" for name, value in zip(names, (
        "FreeBSD", "15.2-RELEASE", "1502000", "", "2", "arm64", "aarch64", "4096",
        "{ 0.10 0.00 0.25 }", "4096"))]
    return {
        "names": names + ["kern.smp", "kern.smp.cpus", "vm.uma.zone with spaces"],
        "types": typed + ["kern.smp: node", "kern.smp.cpus: integer", "vm.uma.zone with spaces: node"],
        "all": values + ["kern.smp.cpus: 2", "kern.version: FreeBSD 15.2", "    GENERIC arm64"],
        "subtree": ["kern.smp.cpus"], "direct": names, "typed": typed, "named": values,
        "formats": ["kern.ostype: A", "hw.ncpu: I", "vm.stats.vm.v_page_size: IU"],
        "descriptions": [f"{name}: description" for name in sysctls.METADATA.split()],
        "unknown": [f"sysctl: unknown oid '{sysctls.UNKNOWN}'"],
        "no-name": ["usage: sysctl ..."], "no-type": ["usage: sysctl ..."], "number": ["4096"],
        **{f"extra{i}": [] for i in range(len(sysctls.OPTIONAL))},
    }


def serial():
    lines = []
    results = example()
    for tag in sysctls.COMMANDS:
        status = int(tag in ("unknown", "no-name", "no-type"))
        lines.extend([f"# echo BEGIN-''{tag}", f"BEGIN-{tag}", *results[tag],
                      f"EXIT-{tag}-{status}", f"DONE-{tag}"])
    return "\r\n".join(lines).encode()


def with_identity():
    lines = []
    for tag, (_, expected) in sysctls.IDENTITY.items():
        status = int(tag == "toolong")
        output = expected or ["Format: Length:16 Dump:0x" + "3c" * 16]
        lines.extend([f"BEGIN-{tag}", *output, f"EXIT-{tag}-{status}", f"DONE-{tag}"])
    return serial() + b"\r\n" + "\r\n".join(lines).encode()


class SysctlTests(unittest.TestCase):
    def test_small_inventory(self):
        results = sysctls.transcript(serial())
        self.assertEqual(results, example())
        sysctls.verify(results, "arm64", 2)

    def test_status_and_truncation(self):
        for bad in (serial()[:-5], serial().replace(b"EXIT-all-0", b"EXIT-all-1"),
                    serial().replace(b"EXIT-unknown-1", b"EXIT-unknown-0")):
            with self.assertRaises(ValueError):
                sysctls.transcript(bad)

    def test_optional_identity(self):
        data = with_identity()
        self.assertEqual(sysctls.transcript(data), example())
        result = sysctls.transcript(data, identity=True)
        self.assertEqual(result["changed"], ["4294967304", "test.invalid", "nothex"])
        self.assertEqual(result["cleared"], [""])
        for invalid in (serial(), data.replace(b"3c", b"4d", 1), data.replace(b"Length:16", b"Length:8"),
                        data.replace(b"4294967304", b"8"), data.replace(b"EXIT-toolong-1", b"EXIT-toolong-0")):
            with self.assertRaises(ValueError):
                sysctls.transcript(invalid, identity=True)

    def test_broken_views(self):
        for tag in ("names", "types", "all", "direct", "typed", "named", "subtree", "number",
                    "descriptions", "formats", "unknown", "no-name", "no-type"):
            with self.subTest(tag=tag), self.assertRaises(ValueError):
                sysctls.verify({**example(), tag: []}, "arm64", 2)

    def test_duplicate_name_wrong_type_or_page_size(self):
        for tag, row in (("names", "hw.ncpu"), ("typed", "vm.stats.vm.v_page_size: integer"),
                         ("named", "vm.stats.vm.v_page_size: 0"), ("subtree", "vm.loadavg")):
            bad = example()
            if tag in ("typed", "named"):
                bad[tag].pop()
            bad[tag].append(row)
            with self.subTest(tag=tag), self.assertRaises(ValueError):
                sysctls.verify(bad, "arm64", 2)


if __name__ == "__main__":
    unittest.main()
