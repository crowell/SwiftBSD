import unittest
import observe


def mask(label, *bits):
    value = sum(1 << n for n in bits)
    words = " ".join(hex((value >> i) & (2**64 - 1)) for i in range(0, 640, 64))
    return f"[abi-mask {label} {words}]\r\n".encode()


class ObservationTests(unittest.TestCase):
    def test_boundary_and_mixed_outcomes(self):
        data = (mask("entered", 3, 63, 64, 127, 639) + mask("value", 3, 64) +
                mask("errno", 3, 127) + mask("unsupported", 3))
        self.assertEqual(observe.masks(data)["entered"].bit_length(), 640)
        rows = observe.survey("arm64", data)
        self.assertEqual(len(rows), 414)
        read = next(r for r in rows if r["number"] == 3)
        self.assertTrue(read["value"] and read["errno"] and read["unsupported"])
        self.assertEqual(read["name"], "read")

    def test_incomplete_or_contradictory_trace(self):
        prefix = mask("entered", 1) + mask("value", 1) + mask("errno")
        for suffix in (b"", mask("unsupported", 1), mask("unsupported") * 2):
            with self.assertRaises(ValueError):
                observe.masks(prefix + suffix)
        with self.assertRaises(ValueError):
            observe.masks(mask("entered") + mask("value", 2) + mask("errno") + mask("unsupported"))


if __name__ == "__main__":
    unittest.main()
