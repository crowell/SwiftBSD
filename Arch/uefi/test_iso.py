"""Read the CD as an ISO filesystem and follow the EFI boot catalog independently."""
import os
from pathlib import Path
from struct import unpack_from
import tempfile
import unittest
from unittest.mock import patch

import iso


def block(cd, number):
    cd.seek(number * 2048)
    return cd.read(2048)


def little(data, offset, width=4):
    return int.from_bytes(data[offset:offset + width], "little")


class IsoTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.app = Path(tmp.name) / "installer.efi"
        self.disk = Path(tmp.name) / "disk.img"
        self.output = Path(tmp.name) / "SwiftBSD.iso"
        # Exercise a partial final FAT cluster and a partial final copy buffer.
        self.app.write_bytes(b"MZ" + bytes(range(256)) * 8)
        self.disk.write_bytes(bytes(range(256)) * 4096 + b"Z" * 2048)

    def test_iso_directory_and_payload(self):
        iso.write_iso(self.app, self.disk, self.output, "x86_64")
        with self.output.open("rb") as cd:
            primary = block(cd, 16)
            self.assertEqual(primary[:7], b"\1CD001\1")
            self.assertEqual(primary[40:72], b"SWIFTBSD".ljust(32))
            self.assertEqual(block(cd, 18)[:7], b"\xffCD001\1")
            size = (16 << 20) + self.disk.stat().st_size
            self.assertEqual(self.output.stat().st_size, size)
            self.assertEqual(little(primary, 80) * 2048, size)
            self.assertEqual(primary[84:88], primary[80:84][::-1])
            root = little(primary, 158)
            for offset, order in [(140, "little"), (148, "big")]:
                table = block(cd, int.from_bytes(primary[offset:offset + 4], order))
                self.assertEqual(int.from_bytes(table[2:6], order), root)
            directory = block(cd, root)
            self.assertEqual(directory[:34], primary[156:190])
            files = {}
            while directory[0]:
                entry = directory[:directory[0]]
                self.assertEqual(len(entry) % 2, 0)
                self.assertEqual(entry[2:6], entry[6:10][::-1])
                self.assertEqual(entry[10:14], entry[14:18][::-1])
                files[entry[33:33 + entry[32]]] = (little(entry, 2) * 2048, little(entry, 10))
                directory = directory[len(entry):]
            self.assertEqual(files[b"SWIFTBSD.IMG;1"], (16 << 20, self.disk.stat().st_size))
            cd.seek(16 << 20)
            self.assertEqual(cd.read(), self.disk.read_bytes())

    def test_efi_boot(self):
        for arch, name in [("arm64", b"BOOTAA64EFI"), ("x86_64", b"BOOTX64 EFI")]:
            iso.write_iso(self.app, self.disk, self.output, arch)
            with self.subTest(arch=arch), self.output.open("rb") as cd:
                boot = block(cd, 17)
                self.assertEqual(boot[:39], b"\0CD001\1" + b"EL TORITO SPECIFICATION".ljust(32, b"\0"))
                catalog = block(cd, little(boot, 71))
                self.assertEqual(catalog[:2], b"\1\xef")
                self.assertEqual(catalog[30:34], b"\x55\xaa\x88\0")
                self.assertEqual(sum(unpack_from("<16H", catalog)) & 0xffff, 0)
                start = little(catalog, 40) * 2048
                size = little(catalog, 38, 2) * 512
                self.assertLessEqual(size, 12 << 20)
                self.assertLessEqual(start + size, 16 << 20)
                cd.seek(start)
                bpb = cd.read(512)
                self.assertEqual(bpb[510:], b"\x55\xaa")
                self.assertEqual(little(bpb, 11, 2), 512)
                self.assertEqual(little(bpb, 19, 2) * 512, size)
                self.assertEqual(bpb[16], 2)
                cd.seek(start + little(bpb, 14, 2) * 512)
                fat = cd.read(little(bpb, 22, 2) * 512)
                self.assertEqual(cd.read(len(fat)), fat)
                root = cd.read(little(bpb, 17, 2) * 32)
                data = cd.tell()
                cluster_size = bpb[13] * 512
                self.assertTrue(4085 <= (start + size - data) // cluster_size < 65525)

                def follow(directory, filename, attr):
                    entries = [directory[i:i + 32] for i in range(0, len(directory), 32)]
                    entry, = [e for e in entries if e[:11] == filename.ljust(11)]
                    self.assertEqual(entry[11], attr)
                    cluster = little(entry, 26, 2)
                    result = bytearray()
                    while cluster < 0xfff8:
                        self.assertGreaterEqual(cluster, 2)
                        self.assertLess(len(result), size)
                        cd.seek(data + (cluster - 2) * cluster_size)
                        result.extend(cd.read(cluster_size))
                        cluster = little(fat, cluster * 2, 2)
                    length = little(entry, 28)
                    return result[:length] if length else result

                efi = follow(root, b"EFI", 0x10)
                boot_dir = follow(efi, b"BOOT", 0x10)
                self.assertEqual(follow(boot_dir, name, 0x20), self.app.read_bytes())

    def test_no_input_overwrite(self):
        alias = self.output.with_suffix(".link")
        alias.symlink_to(self.app)
        os.link(self.disk, self.output)
        for path in (self.app, self.disk, alias, self.output):
            with self.subTest(path=path), self.assertRaisesRegex(ValueError, "output"):
                iso.write_iso(self.app, self.disk, path, "arm64")

    def test_invalid_sizes(self):
        for source, sizes in [(self.disk, (0, 2049, 1 << 32)), (self.app, (0, 12 << 20))]:
            original = source.read_bytes()
            for size in sizes:
                with source.open("wb") as out:
                    out.truncate(size)
                with self.subTest(source=source, size=size), self.assertRaisesRegex(ValueError, "size"):
                    iso.write_iso(self.app, self.disk, self.output, "arm64")
                self.assertFalse(self.output.exists())
            source.write_bytes(original)

    def test_changed_payload_preserves_previous_output(self):
        self.output.write_bytes(b"previous")
        files = set(self.output.parent.iterdir())
        for size in (2048, 8192):
            self.disk.write_bytes(bytes(4096))
            with patch.object(iso, "write_directory", side_effect=lambda *_: self.disk.write_bytes(bytes(size))):
                with self.assertRaisesRegex(ValueError, "payload"):
                    iso.write_iso(self.app, self.disk, self.output, "x86_64")
            self.assertEqual(self.output.read_bytes(), b"previous")
            self.assertEqual(set(self.output.parent.iterdir()), files)


if __name__ == "__main__":
    unittest.main()
