"""Validate both copies of the GPT in the source image and installer tables."""
from contextlib import redirect_stdout
import io
from pathlib import Path
import re
from struct import unpack_from
import tempfile
import unittest
from uuid import UUID
from zlib import crc32

import manifest
import pack


MIB = 1 << 20
GIB_SECTORS = (1 << 30) // 512
ESP = UUID("c12a7328-f81f-11d2-ba4b-00a0c93ec93b")
DATA = UUID("3d84bc35-a87e-46c5-bacd-a0c139cdd333")


class ManifestTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.image = Path(tmp.name) / "disk.img"
        self.header = Path(tmp.name) / "installer.h"

    def check_tables(self, primary, backup, sectors, partitions):
        self.assertEqual(len(primary), 34 * 512)
        self.assertEqual(len(backup), 33 * 512)
        self.assertEqual(primary[510:512], b"\x55\xaa")
        self.assertEqual(primary[450], 0xee)
        self.assertEqual(unpack_from("<II", primary, 454), (1, sectors - 1))
        self.assertEqual(primary[462:510], bytes(48))
        entries = primary[1024:]
        self.assertEqual(entries, backup[:-512])
        disk_id = primary[512 + 56:512 + 72]
        self.assertNotEqual(disk_id, bytes(16))
        for header, current, other, table in [(primary[512:1024], 1, sectors - 1, 2),
                                              (backup[-512:], sectors - 1, 1, sectors - 33)]:
            self.assertEqual(unpack_from("<8sII", header), (b"EFI PART", 0x10000, 92))
            expected = crc32(header[:16] + bytes(4) + header[20:92])
            self.assertEqual(unpack_from("<II", header, 16), (expected, 0))
            self.assertEqual(unpack_from("<4Q", header, 24), (current, other, 34, sectors - 34))
            self.assertEqual(header[56:72], disk_id)
            self.assertEqual(unpack_from("<QIII", header, 72), (table, 128, 128, crc32(entries)))
            self.assertEqual(header[92:], bytes(420))
        ids = {bytes(16), bytes(disk_id)}
        for index, (kind, name, first, last) in enumerate(partitions):
            entry = entries[128 * index:128 * (index + 1)]
            self.assertEqual(entry[:16], kind.bytes_le)
            identifier = bytes(entry[16:32])
            self.assertNotIn(identifier, ids)
            ids.add(identifier)
            self.assertEqual(unpack_from("<QQQ", entry, 32), (first, last, 0))
            self.assertEqual(entry[56:], name.encode("utf-16le").ljust(72, b"\0"))
        self.assertEqual(entries[len(partitions) * 128:], bytes((128 - len(partitions)) * 128))

    def test_all_target_capacities(self):
        # At the maximum payload size the data partition starts exactly
        # one sector past the ESP. A smaller image leaves free space.
        for mib in (80, 992, 1024):
            for gib in range(5, 66):
                with self.subTest(mib=mib, gib=gib):
                    primary, backup = manifest.geometry(mib * MIB, 0x12345678, gib)
                    sectors = gib * GIB_SECTORS
                    self.check_tables(primary, backup, sectors, [
                        (ESP, "SwiftBSD", 2048, mib * 2048 - 2049),
                        (DATA, "SwiftBSD Data", GIB_SECTORS - 2048, sectors - 2049),
                    ])

    def test_generated_header(self):
        app = self.image.with_suffix(".efi")
        app.write_bytes(b"SwiftBSD")
        pack.write_image(app, self.image, None)
        with self.image.open("rb") as src:
            primary = src.read(34 * 512)
            src.seek(-33 * 512, 2)
            backup = src.read()
            src.seek(0)
            sums = [crc32(block) for block in iter(lambda: src.read(MIB), b"")]
        self.check_tables(primary, backup, 80 * 2048, [(ESP, "SwiftBSD", 2048, 79 * 2048 - 1)])
        with redirect_stdout(io.StringIO()):
            manifest.emit(self.image, self.header)
        text = self.header.read_text()
        self.assertIn("cd_lba = 8192", text)
        self.assertIn(f"data_lba = {GIB_SECTORS - 2048}", text)
        checks = re.search(r"checksums\[\] = \{([\d,]+)\}", text)
        self.assertEqual(list(map(int, checks[1].split(","))), sums)
        # The installer zero-fills the remainder of the primary table and
        # reuses its partition entries before the final 92-byte header.
        tables = re.findall(r"\{\{([\d,]+)\},\{([\d,]+)\}\}", text)
        self.assertEqual(len(tables), 61)
        for gib, (first, last) in enumerate(tables, 5):
            primary, backup = manifest.geometry(80 * MIB, crc32(app.read_bytes()), gib)
            prefix = bytes(map(int, first.split(","))).ljust(34 * 512, b"\0")
            suffix = prefix[1024:] + bytes(map(int, last.split(","))).ljust(512, b"\0")
            self.assertEqual(prefix, primary)
            self.assertEqual(suffix, backup)

    def test_reject_damaged_source(self):
        app = self.image.with_suffix(".efi")
        app.write_bytes(b"SwiftBSD")
        pack.write_image(app, self.image, None)
        for offset, copy in [(512 + 16, "primary"), (1024, "primary"),
                             (-33 * 512, "backup"), (-512 + 16, "backup")]:
            with self.subTest(offset=offset), self.image.open("r+b") as disk:
                disk.seek(offset, 2 if offset < 0 else 0)
                original = disk.read(1)
                disk.seek(-1, 1)
                disk.write(bytes([original[0] ^ 1]))
                disk.flush()
                with self.assertRaisesRegex(ValueError, copy):
                    manifest.emit(self.image, self.header)
                self.assertFalse(self.header.exists())
                disk.seek(-1, 1)
                disk.write(original)

    def test_reject_overflow_and_overlap(self):
        for gib in (4, 66):
            with self.assertRaises(ValueError):
                manifest.geometry(80 * MIB, 0, gib)
        for mib in (64, 81, 1040):
            with self.image.open("wb") as image:
                image.truncate(mib * MIB)
            with self.assertRaises(ValueError):
                manifest.emit(self.image, self.header)
        with self.assertRaises(ValueError):
            manifest.geometry(1040 * MIB, 0, 5)
        sectors = 5 * GIB_SECTORS
        for data in [(4095, 1), (4096, sectors - 4096 - 32)]:
            with self.assertRaises(ValueError):
                pack.partition_tables(sectors, 2048, 4096, 0, data)


if __name__ == "__main__":
    unittest.main()
