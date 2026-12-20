"""Check XIAO packaging without a board or a cross compiler."""
from pathlib import Path
import struct
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Tools"))
import uf2


class ApplicationUF2(unittest.TestCase):
    vectors = struct.pack("<II", 0x20040000, 0x27101)

    def test_blocks(self):
        image = self.vectors + bytes(range(256))
        output = uf2.encode(image)
        self.assertEqual(len(output), 1024)
        for index in range(2):
            block = output[index * 512:(index + 1) * 512]
            self.assertEqual(struct.unpack_from("<8I", block),
                             (0x0A324655, 0x9E5D5157, 0x2000, 0x27000 + index * 256,
                              256, index, 2, 0xADA52840))
            self.assertEqual(block[288:508], bytes(220))
            self.assertEqual(block[508:], struct.pack("<I", 0x0AB16F30))
        self.assertEqual(output[32:288] + output[544:800], image.ljust(512, b"\xff"))

    def test_partition_limit(self):
        full = self.vectors.ljust(0xC3000, b"\xff")
        output = uf2.encode(full)
        self.assertEqual(struct.unpack_from("<I", output, len(output) - 512 + 12)[0], 0xE9F00)
        with self.assertRaises(ValueError):
            uf2.encode(full + b"\0")

    def test_invalid_vectors(self):
        for image in (b"", self.vectors, struct.pack("<II", 0x20040008, 0x27009) + bytes(8),
                      struct.pack("<II", 0x20040000, 0x27008) + bytes(8),
                      struct.pack("<II", 0x20040000, 0x101) + bytes(512)):
            with self.subTest(image=image[:8]), self.assertRaises(ValueError):
                uf2.encode(image)


if __name__ == "__main__":
    unittest.main()
