"""Offline checks for reference image selection. No guest or downloads."""
from pathlib import Path
import unittest
from unittest.mock import patch

import reference


class ReferenceTests(unittest.TestCase):
    @patch.object(reference, "programs")
    def test_stale_abi(self, programs):
        image = Path("abi.img")
        names = sorted(p.stem for p in (reference.ROOT / "Tests/abi").glob("*.c"))
        programs.return_value = dict.fromkeys(names, b"elf")
        self.assertEqual(set(reference.select_probes("amd64", [image], [])), set(names))
        del programs.return_value[names[-1]]
        programs.return_value["obsolete"] = b"old"
        with self.assertRaisesRegex(ValueError, f"missing .*{names[-1]}.*unexpected .*obsolete"):
            reference.select_probes("amd64", [image], [])
        subset = reference.select_probes("amd64", [image], [names[0]])
        self.assertEqual(subset, {names[0]: b"elf"})
        with self.assertRaisesRegex(ValueError, "missing probes"):
            reference.select_probes("amd64", [image], [names[-1]])

    @patch.object(reference, "programs")
    def test_extra_volume(self, programs):
        images = [Path("threads.img"), Path("ipc.img")]
        programs.side_effect = [{"pthread": b"elf"}, {"rights": b"elf", "pty": b"elf"}]
        with self.assertRaisesRegex(ValueError, "missing .*socketat"):
            reference.select_probes("arm64", images, [])


if __name__ == "__main__":
    unittest.main()
