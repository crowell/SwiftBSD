"""Check staging of the offline repository and the native online client."""
import io
import json
from pathlib import Path
import sys
import tarfile
import unittest

import quarterly
import repository
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import packages


class Repository(unittest.TestCase):
    def setUp(self):
        self.rows = {}
        for name in ("zip", "app", "lib"):
            self.rows[name] = dict(name=name, prefix="/usr/local", version="1",
                                   path=f"All/Hashed/{name}$abcdefgh.pkg",
                                   pkgsize=len(name), sum=repository.checksum(io.BytesIO(name.encode())))
        self.rows["app"]["deps"] = {"lib": {}}

    def test_offline_metadata(self):
        selected = repository.closure(self.rows, ["app"], False)
        metadata = quarterly.metadata(list(selected.values()))
        with tarfile.open(fileobj=io.BytesIO(metadata["data.pkg"])) as tar:
            rows = json.load(tar.extractfile("data"))["packages"]
        self.assertEqual([row["name"] for row in rows], ["app", "lib"])
        with tarfile.open(fileobj=io.BytesIO(metadata["packagesite.pkg"])) as tar:
            self.assertEqual([json.loads(row) for row in tar.extractfile("packagesite.yaml")], rows)

    def test_names_and_boundaries(self):
        for name in ("", "a/b", "app,,zip", "app?x", "../app"):
            with self.assertRaises(ValueError):
                repository.check_row(name, dict(self.rows["app"], name=name))
        with self.assertRaises(ValueError):
            repository.check_row("app", dict(self.rows["app"], path="../elsewhere"))
        repository.check_row("app", dict(self.rows["app"], pkgsize=(16 << 20) + 1))
        large = dict(self.rows["app"], pkgsize=270 << 20)
        with self.assertRaises(ValueError):
            repository.check_row("app", large)
        repository.check_row("app", large, max_bytes=512 << 20)
        with self.assertRaises(ValueError):
            repository.check_row("app", dict(large, pkgsize=(512 << 20) + 1), max_bytes=512 << 20)

    def test_ambiguous_names_and_abi_filter(self):
        row = dict(self.rows["app"], abi="FreeBSD:15:amd64")
        other = dict(self.rows["lib"], abi="FreeBSD:15:aarch64")
        payload = b"\n".join(json.dumps(r).encode() for r in (row, other, row))
        rows = repository.packages(payload, "amd64")
        self.assertEqual(rows, {})
        with self.assertRaisesRegex(ValueError, "missing or ambiguous"):
            repository.closure(rows, ["app"], False)

    def test_dependency_digest(self):
        with self.assertRaisesRegex(ValueError, "digest mismatch"):
            repository.verify(io.BytesIO(b"bad"), self.rows["lib"])
        repository.verify(io.BytesIO(b"lib"), self.rows["lib"])

    def test_desktop_client(self):
        nodes = {}
        packages.desktop_client(lambda path, data=b"", mode=0, kind=tarfile.REGTYPE:
                                nodes.update({path: (data, kind)}))
        for path in ("bin/pkg", "sbin/pkg", "sbin/pkg-static"):
            self.assertEqual(nodes["/usr/local/" + path], (b"/packages/pkg-static", tarfile.SYMTYPE))
        self.assertEqual(nodes["/usr/local/etc/pkg.conf"], (b"/packages/online.conf", tarfile.SYMTYPE))
        config = nodes["/packages/online.conf"][0]
        self.assertIn(b'REPOS_DIR: ["/etc/pkg", "/packages/ports"]', config)
        self.assertIn(b'TMPDIR: "/data/cache"', config)
        self.assertEqual(nodes["/packages/ports/FreeBSD.conf"][0], b"FreeBSD-ports-kmods: { enabled: no }\n")


if __name__ == "__main__":
    unittest.main()
