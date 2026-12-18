"""Offline tests for the signed FreeBSD package probe."""
import io
import json
import stat
import subprocess
import sys
import tarfile
import unittest

sys.dont_write_bytecode = True
import stage
import repository


class Probe(unittest.TestCase):
    def test_firefox_window(self):
        from session import firefox_window
        title = b"SwiftBSD 44abc"
        tree = (b'     0x1000001 "firefox": ("firefox" "Firefox")  10x10+10+10  +10+10\n'
                b'     0x1000023 "SwiftBSD 44abc - Mozilla Firefox": ("Navigator" "firefox")  '
                b'800x600+1+25  -10+80\n')
        self.assertEqual(firefox_window(tree, title), ("0x1000023", (0, 80, 790, 680)))
        self.assertIsNone(firefox_window(tree, b"SwiftBSD 00def"))
        self.assertIsNone(firefox_window(tree.replace(b"800x600", b"10x10"), title))
        self.assertIsNone(firefox_window(tree.replace(b"-10+80", b"+1050+80"), title))
        self.assertIsNone(firefox_window(tree.replace(b'"firefox")', b'"Dillo")'), title))

    def test_firefox_pixels(self):
        from session import firefox_painted
        bounds = (20, 10, 600, 340)
        frame = bytearray(1024 * 768 * 3)
        def fill(x, y, w, h, rgb):
            for row in range(y, y + h):
                start = (1024 * row + x) * 3
                frame[start:start + w * 3] = bytes.fromhex(rgb) * w
        fill(24, 100, 540, 200, "184563")
        fill(24, 80, 540, 20, "ffad56")
        self.assertFalse(firefox_painted(frame, bounds))
        fill(90, 150, 50, 20, "ffffff")
        self.assertTrue(firefox_painted(frame, bounds))
        self.assertFalse(firefox_painted(frame, (600, 10, 1024, 340)))
        fill(24, 80, 540, 20, "000000")
        self.assertFalse(firefox_painted(frame, bounds))

    def test_digest(self):
        # Legacy 512-bit digests are encoded low bits first in pkg.
        digest = ("2$tbt49a1x7ghzretnyjzsaxsp5j6hdmxpkzoqoye3icp4quriazmyy5a56t77jcbw"
                  "ji8poiqrnzkz811r6t48eh8nqxdtudog3mx14yy")
        row = dict(name="test", pkgsize=7, sum=digest)
        repository.verify(io.BytesIO(b"FreeBSD"), row)
        for invalid in (b"FreeBS", b"FreeBSD!", b"FreeBsd"):
            with self.assertRaises(ValueError):
                repository.verify(io.BytesIO(invalid), row)

    def test_dependency_filter(self):
        rows = {"a": dict(shlibs_required=["libb.so"], deps={"b": {}, "c": {}}),
                "b": dict(shlibs_provided=["libb.so"], deps={"a": {}}), "c": {}}
        self.assertEqual(list(repository.closure(rows, ["a"], True)), ["a", "b"])
        self.assertEqual(list(repository.closure(rows, ["a"], False)), ["a", "b", "c"])
        with self.assertRaises(ValueError):
            repository.closure(rows, ["missing"], False)

    def test_desktop_selection_is_separate(self):
        for path in ("bin/xfdesktop", "bin/Thunar", "bin/mousepad", "bin/iceauth",
                     "bin/xfce4-terminal", "bin/dillo", "libexec/dillo/dpi/file/file.dpi",
                     "share/themes/Default/xfwm4/themerc", "share/fonts/dejavu/DejaVuSans.ttf",
                     "lib/xfce4/panel/plugins/liblauncher.so", "share/licenses/dillo-3.2.0/LICENSE"):
            self.assertFalse(stage.selected("/usr/local/" + path))
            self.assertTrue(stage.selected("/usr/local/" + path, desktop=True))
        for path in ("/etc/machine-id", "/usr/local/etc/swiftbsd-panel.sh", "/usr/local/sbin/pkg"):
            self.assertFalse(stage.selected(path, desktop=True))
        self.assertFalse(stage.selected("/usr/local/lib/libvte-2.91-gtk4.so.0", desktop=True))
        self.assertTrue(set(repository.ROOTS) < set(repository.DESKTOP))
        self.assertEqual(len(repository.DESKTOP), len(set(repository.DESKTOP)))

    def test_desktop_hostname(self):
        original = b"::1 localhost\n127.0.0.1 localhost"
        source = io.BytesIO()
        with tarfile.open(fileobj=source, mode="w:xz") as archive:
            for name in ("./etc/hosts", "./etc/hosts.allow"):
                entry = tarfile.TarInfo(name)
                entry.size = len(original)
                archive.addfile(entry, io.BytesIO(original))
        for desktop in (False, True):
            source.seek(0)
            output = io.BytesIO()
            nodes = stage.BASE["payloads"](source, output, swiftbsd_host=desktop)
            data = output.getvalue()
            for path, node in nodes.items():
                self.assertEqual(node.start % 4096, 0)
                expected = original
                if desktop and path == b"/etc/hosts":
                    expected += b"\n127.0.0.1\t\tswiftbsd\n"
                self.assertEqual(data[node.start:node.start + node.size], expected)

    def test_desktop_config(self):
        # Start deliberately unaligned, like a package ending with a symlink.
        output = io.BytesIO()
        output.write(b"symlink")
        nodes = {}
        for path in (b"/usr", b"/etc"):
            item = tarfile.TarInfo("." + path.decode())
            item.type = tarfile.DIRTYPE
            nodes[path] = stage.BASE["Node"](item)
        stage.desktop_config(nodes, output)
        data = output.getvalue()
        for path, node in nodes.items():
            if node.member.isfile():
                self.assertEqual(node.start % 4096, 0, path)
                self.assertEqual(node.member.mode, 0o444)
                self.assertLessEqual(node.start + node.size, len(data))
        identifier = nodes[b"/etc/machine-id"]
        self.assertRegex(data[identifier.start:identifier.start + identifier.size], rb"^[0-9a-f]{32}\n$")
        self.assertIn(b"/usr/local/etc/swiftbsd-panel.sh", nodes)
        self.assertNotIn(b"/etc/rc.local", nodes)
        self.assertNotIn(b"/etc/rc.conf.local", nodes)
        with self.assertRaises(ValueError):
            stage.desktop_config(nodes, output)

    def test_standalone_desktop(self):
        from session import XORG_CONFIG
        output = io.BytesIO()
        nodes = {}
        for path in (b"/usr", b"/etc"):
            item = tarfile.TarInfo("." + path.decode())
            item.type = tarfile.DIRTYPE
            nodes[path] = stage.BASE["Node"](item)
        provenance = {"abi": "amd64", "packages": [{"name": "dillo"}]}
        stage.desktop_config(nodes, output, autostart=True, provenance=provenance)

        def contents(path):
            node = nodes[path]
            self.assertEqual(node.start % 4096, 0)
            return output.getvalue()[node.start:node.start + node.size]

        script = b"/usr/local/etc/swiftbsd-session.sh"
        self.assertIn(script, contents(b"/etc/rc.local"))
        self.assertEqual(json.loads(contents(b"/usr/local/share/swiftbsd/packages.json")), provenance)
        services = contents(b"/etc/rc.conf.local").splitlines()
        self.assertIn(b'newsyslog_enable="YES"', services)
        self.assertIn(b'syslogd_enable="YES"', services)
        self.assertIn(b'syslogd_flags="-ss"', services)
        self.assertNotIn(b'cron_enable="YES"', services)
        self.assertIn(b"xfce4-session", contents(script))
        self.assertIn(b"/data/home", contents(script))
        self.assertIn(b"pkg install", contents(b"/usr/local/share/swiftbsd/index.html"))
        self.assertEqual(XORG_CONFIG.encode(), contents(b"/usr/local/etc/X11/swiftbsd.conf"))


    def test_cron_profile(self):
        def fixture():
            nodes = {}
            for path in (b"/usr", b"/etc", b"/etc/cron.d", b"/usr/local/etc/cron.d", b"/var/cron/tabs"):
                item = tarfile.TarInfo("." + path.decode())
                item.type = tarfile.DIRTYPE
                nodes[path] = stage.BASE["Node"](item)
            for path in (b"/etc/crontab", b"/etc/cron.d/at", b"/usr/local/etc/cron.d/other",
                         b"/var/cron/tabs/root", b"/usr/sbin/cron", b"/etc/rc.d/cron"):
                nodes[path] = stage.BASE["Node"](tarfile.TarInfo("." + path.decode()))
            return nodes

        original = fixture()
        ordinary = original.copy()
        stage.desktop_config(ordinary, io.BytesIO(), autostart=True)
        self.assertTrue(original.keys() <= ordinary.keys())
        nodes = original.copy()
        output = io.BytesIO()
        stage.desktop_config(nodes, output, autostart=True, cron=True)
        self.assertEqual(original.keys() - nodes.keys(), {
            b"/etc/crontab", b"/etc/cron.d/at", b"/usr/local/etc/cron.d/other", b"/var/cron/tabs/root"})
        services = nodes[b"/etc/rc.conf.local"]
        self.assertIn(b'cron_enable="YES"', output.getvalue()[services.start:services.start + services.size])
        self.assertIs(nodes[b"/usr/sbin/cron"], original[b"/usr/sbin/cron"])
        self.assertIs(nodes[b"/etc/rc.d/cron"], original[b"/etc/rc.d/cron"])
        with self.assertRaisesRegex(ValueError, "requires a standalone desktop"):
            stage.desktop_config(fixture(), io.BytesIO(), cron=True)
        unsafe = fixture()
        unsafe[b"/var/cron/tabs"].member.type = tarfile.SYMTYPE
        with self.assertRaisesRegex(ValueError, "unexpected cron directory"):
            stage.desktop_config(unsafe, io.BytesIO(), autostart=True, cron=True)

    def test_cached_images(self):
        tested = 0
        header, entry = stage.BASE["HEADER"], stage.BASE["ENTRY"]
        for abi, (expected, _) in stage.MACHINES.items():
            image = stage.BUILD / "xfce" / abi / "xfce.img"
            if not image.is_file():
                continue
            tested += 1
            with image.open("rb") as source:
                magic, machine, size, count, table, strings = header.unpack(source.read(header.size))
                self.assertEqual((magic, machine, size), (b"SBF1", expected, image.stat().st_size))
                self.assertLess(size, stage.BASE["LIMIT"])
                self.assertEqual(strings, table + entry.size * count)
                source.seek(table)
                index = source.read()
            required = {b"/etc/rc.conf", b"/etc/fstab", b"/etc/resolv.conf",
                        b"/etc/machine-id", b"/usr/local/etc/swiftbsd-panel.sh",
                        b"/usr/local/bin/xfce4-terminal", b"/usr/local/bin/dillo",
                        b"/usr/local/share/swiftbsd/index.html", b"/usr/local/libexec/dillo/dpi/file/file.dpi",
                        b"/usr/local/bin/xfce4-session", b"/usr/local/bin/mousepad", b"/bin/sh"}
            for record in entry.iter_unpack(index[:strings - table]):
                _, _, mode, _, _, _, _, address, length, _, start, _, amount = record
                if stat.S_ISREG(mode):
                    path = index[address - table:address - table + length]
                    self.assertEqual(start % 4096, 0, path)
                    self.assertLessEqual(start + amount, table, path)
                    required.discard(path)
            self.assertFalse(required)
        if not tested:
            self.skipTest("no staged Xfce images")

    def test_member_filter(self):
        item = tarfile.TarInfo("./usr")
        item.type = tarfile.DIRTYPE
        nodes = {b"/usr": stage.BASE["Node"](item)}
        for path, target, mode in (
                ("/etc/passwd", "passwd", 0o644),
                ("/usr/local/lib/../lib.so", "x", 0o644),
                ("/usr/local/lib/lib.so", "../../etc/passwd", 0o777),
                ("/usr/local/bin/xeyes", "xeyes", 0o4755)):
            link = tarfile.TarInfo(path)
            link.type, link.linkname, link.mode = tarfile.SYMTYPE, target, mode
            with self.assertRaises(ValueError):
                stage.append_member(nodes, io.BytesIO(), None, link, 183)
        self.assertFalse(stage.selected("+POST_INSTALL"))
        self.assertFalse(stage.selected("/usr/local/bin/other"))

    def test_repository_authentication(self):
        tested = 0
        for abi in repository.ABI.values():
            cache = stage.BUILD / "xfce" / abi
            archive = cache / "packagesite.pkg"
            if not archive.is_file():
                continue
            tested += 1
            with archive.open("rb") as source:
                _, digest = repository.signed_index(source, cache)
                with repository.decompress(source, 129 * repository.MIB) as tar:
                    key = tar.extractfile("packagesite.yaml.pub").read()
                    signature = tar.extractfile("packagesite.yaml.sig").read()
            packages = {}
            for lock in ("selection.json", "desktop-selection.json", "desktop-apps-selection.json"):
                if (cache / lock).is_file():
                    selection = json.loads((cache / lock).read_text())
                    self.assertEqual(digest, selection["packagesite_sha256"])
                    for package in selection["packages"]:
                        self.assertEqual(package, packages.setdefault(package["name"], package))
            with self.assertRaisesRegex(ValueError, "unknown key"):
                repository.authenticate(b"altered", key + b" ", signature, cache)
            with self.assertRaises(subprocess.CalledProcessError):
                repository.authenticate(b"altered", key, signature, cache)
            for package in packages.values():
                path = cache / (package["name"] + ".pkg")
                if path.is_file():
                    with path.open("rb") as data:
                        repository.verify(data, package)
        if not tested:
            self.skipTest("stage.py has not yet cached any signed catalogues")


if __name__ == "__main__":
    unittest.main()
