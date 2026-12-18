"""Exercise the SBF1 metadata generator without a compiler, VM or release archive."""
import io
from pathlib import Path
import runpy
import stat
import struct
import tarfile
import unittest

native = runpy.run_path(str(Path(__file__).with_name("native-login.py")))
layout = native["layout"]
base = native["base"]
HEADER, ENTRY = base["HEADER"], base["ENTRY"]


def site(machine=62, omit=None, hostname=False):
    output = io.BytesIO()
    output.write(bytes(HEADER.size))
    nodes = {}

    def entry(path, kind, data=b""):
        if path == omit:
            return
        name = "." + path if path != "/" else "."
        info = tarfile.TarInfo(name)
        info.type, info.uid, info.gid = kind, 17, 23
        if info.islnk():
            info.linkname = "./rescue/["
        if info.isfile():
            output.write(bytes(-output.tell() % 4096))
        nodes[path.encode()] = base["Node"](info, output.tell(), len(data))
        output.write(data)

    for path in ("/", "/bin", "/boot", "/etc", "/rescue", "/var", "/usr", "/usr/lib"):
        entry(path, tarfile.DIRTYPE)
    entry("/bin/sh", tarfile.REGTYPE, b"disk shell bytes")
    entry("/bin/test", tarfile.REGTYPE)
    entry("/boot/loader.efi", tarfile.REGTYPE, b"old loader")
    entry("/etc/motd", tarfile.SYMTYPE, b"/var/run/motd")
    for config in native["CONFIG"]:
        entry(config.decode(), tarfile.REGTYPE, b"config " + config)
    if hostname:
        entry("/etc/hostname", tarfile.REGTYPE, b"wrong")
    entry("/rescue/[", tarfile.REGTYPE, b"rescue executable")
    entry("/rescue/echo", tarfile.LNKTYPE)
    entry("/usr/lib/libc.a", tarfile.REGTYPE, b"static archive")
    entry("/var/state", tarfile.REGTYPE, b"other dataset")
    base["finish"](machine, nodes, output)
    return output.getvalue()


def entries(image):
    _, _, _, _, table, strings = HEADER.unpack_from(image)
    return {image[r[7]:r[7]+r[8]]: (i, r)
            for i, r in enumerate(ENTRY.iter_unpack(image[table:strings]))}


class NativeLoginTests(unittest.TestCase):
    def test_reassemble(self):
        for machine in (62, 183):
            data = layout(site(machine))
            cut, = struct.unpack_from("<I", data)
            self.assertEqual(cut % 4096, 0)
            magic, arch, size, count, table, strings = HEADER.unpack_from(data, 4)
            self.assertEqual((magic, arch), (b"SBF1", machine))
            self.assertEqual(strings, table + count * ENTRY.size)
            self.assertEqual(len(data), 4 + cut + size - table)
            self.assertNotIn(b"disk shell bytes", data)
            self.assertNotIn(b"rescue executable", data)
            image = data[4:4+cut] + bytes(table - cut) + data[4+cut:]
            rows = entries(image)
            self.assertEqual(len(rows), count)
            for excluded in (b"/var/state", b"/boot/loader.efi", b"/usr/lib/libc.a"):
                self.assertNotIn(excluded, rows)
            for path, (index, row) in rows.items():
                start, n, length = row[10:]
                if stat.S_ISDIR(row[2]):
                    children = list(rows)[start:start+n]
                    self.assertEqual(children, sorted(children))
                    self.assertTrue(all(rows[child][1][0] == index for child in children))
                elif stat.S_ISLNK(row[2]):
                    self.assertLess(start, cut)
                    self.assertEqual(image[start:start+length], b"/var/run/motd")
                elif path in native["CONFIG"]:
                    self.assertLess(start, cut)
                    self.assertEqual(image[start:start+length], b"config " + path)
                else:
                    self.assertEqual(start % 4096, 0)
                    self.assertGreaterEqual(start, cut)
                    self.assertLessEqual(start + length, table)
            canonical, file = rows[b"/rescue/["]
            linked = rows[b"/rescue/echo"][1]
            self.assertEqual(linked[1:6], (canonical + 1024, file[2], 17, 23, 2))
            self.assertEqual(linked[10:], file[10:])
            self.assertEqual(rows[b"/etc/hostname"][1][12], len(b"swiftbsd-native\n"))
            self.assertEqual(rows[b"/bin/test"][1][12], 0)
            self.assertIn(b"/var", rows)
            self.assertIn(b"/boot", rows)

    def test_bad_site(self):
        original = site()
        for bad in (original[:-1], b"BAD!" + original[4:], site(machine=7),
                    site(omit="/etc/rc.conf"), site(hostname=True)):
            with self.assertRaises(ValueError):
                layout(bad)

    def test_corrupt_entry(self):
        original = site()
        table = HEADER.unpack_from(original)[4]
        rows = entries(original)
        for path, field, value in ((b"/bin/sh", 1, 2), (b"/etc/rc.conf", 7, 1),
                                   (b"/bin/sh", 10, table), (b"/etc/motd", 12, 0),
                                   (b"/rescue/echo", 1, rows[b"/bin/sh"][0] + 1024)):
            with self.subTest(path=path, field=field):
                damaged = bytearray(original)
                index, row = rows[path]
                fields = list(row)
                fields[field] = value
                ENTRY.pack_into(damaged, table + index * ENTRY.size, *fields)
                with self.assertRaises(ValueError):
                    layout(bytes(damaged))


if __name__ == "__main__":
    unittest.main()
