"""Exercise the guest-facing repository with a local fixture and no network."""
import io
import json
from pathlib import Path
import tarfile
import tempfile
import unittest
from unittest.mock import patch

import quarterly
import repository


class Subset(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.repo = quarterly.Quarterly.__new__(quarterly.Quarterly)
        self.repo.directory = Path(temp.name)
        self.repo.base = "https://invalid.example/"
        self.repo.served = set()
        self.repo.rows = {}
        for name in ("zip", "app", "lib"):
            self.repo.rows[name] = dict(name=name, prefix="/usr/local", version="1",
                                        path=f"All/Hashed/{name}$abcdefgh.pkg",
                                        pkgsize=len(name), sum=repository.checksum(io.BytesIO(name.encode())))
        self.repo.rows["app"]["deps"] = {"lib": {}}
        no_network = patch("repository.subprocess.run", side_effect=AssertionError("network access"))
        no_network.start()
        self.addCleanup(no_network.stop)

    def test_metadata(self):
        payload = self.repo.request("app,app", "data.pkg")
        with tarfile.open(fileobj=io.BytesIO(payload)) as tar:
            rows = json.load(tar.extractfile("data"))["packages"]
        self.assertEqual([row["name"] for row in rows], ["app", "lib"])
        self.assertEqual(self.repo.served, set())

    def test_names_and_boundaries(self):
        for query in ("", "a/b", "app,,zip", "app?x", "missing", "x" * 1025):
            with self.assertRaises(ValueError):
                self.repo.request(query, "meta.conf")
        for path in ("../app", self.repo.rows["zip"]["path"]):
            with self.assertRaises(FileNotFoundError):
                self.repo.request("app", path)
        self.repo.rows["lib"]["path"] = "../elsewhere"
        with self.assertRaises(ValueError):
            self.repo.request("app", "data.pkg")

    def test_dependency_digest_before_delivery(self):
        row = self.repo.rows["lib"]
        cache = self.repo.directory / ("quarterly-" + row["sum"][2:] + ".pkg")
        cache.write_bytes(b"bad")
        with self.assertRaisesRegex(ValueError, "digest mismatch"):
            self.repo.request("app", row["path"])
        self.assertEqual(self.repo.served, set())
        cache.write_bytes(b"lib")
        self.assertEqual(self.repo.request("app", row["path"]), b"lib")
        self.assertEqual(self.repo.served, {"lib"})


if __name__ == "__main__":
    unittest.main()
