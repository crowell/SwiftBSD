"""Offline tests for the signed FreeBSD package probe."""
import io
import json
import subprocess
import sys
import tarfile
import unittest

sys.dont_write_bytecode = True
import stage
import repository


class Probe(unittest.TestCase):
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
                     "share/themes/Default/xfwm4/themerc", "share/fonts/dejavu/DejaVuSans.ttf",
                     "lib/xfce4/panel/plugins/liblauncher.so"):
            self.assertFalse(stage.selected("/usr/local/" + path))
            self.assertTrue(stage.selected("/usr/local/" + path, desktop=True))
        for path in ("/etc/machine-id", "/usr/local/etc/swiftbsd-xfce.sh", "/usr/local/sbin/pkg"):
            self.assertFalse(stage.selected(path, desktop=True))
        self.assertTrue(set(repository.ROOTS) < set(repository.DESKTOP))
        self.assertEqual(len(repository.DESKTOP), len(set(repository.DESKTOP)))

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
            selection = json.loads((cache / "selection.json").read_text())
            self.assertEqual(digest, selection["packagesite_sha256"])
            with self.assertRaisesRegex(ValueError, "unknown key"):
                repository.authenticate(b"altered", key + b" ", signature, cache)
            with self.assertRaises(subprocess.CalledProcessError):
                repository.authenticate(b"altered", key, signature, cache)
            for package in selection["packages"]:
                path = cache / (package["name"] + ".pkg")
                if path.is_file():
                    with path.open("rb") as data:
                        repository.verify(data, package)
        if not tested:
            self.skipTest("stage.py has not yet cached any signed catalogues")


if __name__ == "__main__":
    unittest.main()
