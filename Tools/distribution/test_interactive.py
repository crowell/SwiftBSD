"""Offline format and disk selection checks for the amd64 installation media."""
from functools import reduce
import hashlib
import operator
from pathlib import Path
import struct
import subprocess
import tarfile
import tempfile
import unittest

import interactive
import interactive_iso


class InteractiveTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)

    def test_partition_layout(self):
        source = self.root / "source"
        target = self.root / "target"
        label = (interactive.SLICE + 1) * 512
        sb = interactive.ROOT * 512 + 65536
        with source.open("xb") as image:
            image.truncate((interactive.ROOT + 256) * 512)
            image.seek(450)
            image.write(b"\xef")
            image.seek(466)
            image.write(struct.pack("<B3xII", 0xa5, interactive.SLICE, 272))
            image.seek(510)
            image.write(b"\x55\xaa")
            image.seek(label)
            image.write(struct.pack("<I134xH8xII4xB", 0x82564557, 8, 256, 16, 7))
            image.seek(sb + 680)
            image.write(b"FreeBSD_Install\0")
            image.seek(sb + 1372)
            image.write(struct.pack("<I", 0x19540119))
        prefix = interactive.split(source, target)
        self.assertEqual(len(prefix), interactive.ROOT * 512)
        length = target.stat().st_size // 512
        self.assertEqual(length, 256 + interactive.EXTRA // 512)
        self.assertEqual(struct.unpack_from("<I", prefix, 474)[0], length + 16)
        self.assertEqual(struct.unpack_from("<II", prefix, label + 148), (length, 16))
        for offset in (52, 60, 180):
            self.assertEqual(struct.unpack_from("<I", prefix, label + offset)[0], length + 16)
        self.assertEqual(reduce(operator.xor, struct.unpack_from("<138H", prefix, label)), 0)
        for path, start, name in [(source, sb, b"FreeBSD_Install"), (target, 65536, interactive.LABEL)]:
            with path.open("rb") as image:
                image.seek(start + 680)
                self.assertEqual(image.read(32).rstrip(b"\0"), name)
        with self.assertRaises(FileExistsError):
            interactive.split(source, target)

    def test_payload(self):
        archive = self.root / "setup.tar"
        base = self.root / "base.txz"
        base.write_bytes(b"base")
        digest = hashlib.sha256(base.read_bytes()).hexdigest()
        interactive.payload(archive, b"efi", base, digest, 98765)
        with tarfile.open(archive) as bundle:
            members = {item.name: bundle.extractfile(item).read() for item in bundle}
        self.assertEqual(set(members), {"base.txz", "swift.tar", "swiftbsd-install", "run.sh", "ufs", "zfs"})
        for name in ("base.txz", "swift.tar", "ufs", "zfs"):
            sha = hashlib.sha256(members[name]).hexdigest()
            self.assertIn(sha.encode(), members["swiftbsd-install"])
        for fs in ("ufs", "zfs"):
            self.assertEqual(members[fs].count(b"SWIFTBSD_TARGET"), 1)
            self.assertNotIn(b"vtbd2", members[fs])
        self.assertIn(b"98765", members["run.sh"])
        for name in ("run.sh", "swiftbsd-install"):
            subprocess.run(["sh", "-n"], input=members[name], check=True)

    def test_busy_and_invalid_disks(self):
        # No host device or mount is accessed. Stand in for /dev nodes
        # and both FreeBSD queries while preserving the selection logic.
        script = interactive.SCRIPT.read_text()
        function = script[script.index("eligible()"):script.index("[ -t 0 ] && [ -t 1 ]")]
        function = function.replace('[ -c "/dev/$1" ]', '[ "$1" = "$DISK" ]')
        info = "Geom name: ada2\nMediasize: 4294967296 (4.0G)\nSectorsize: 512\nMode: r0w0e0"
        shell = """mount() { echo "$MOUNTS"; }
geom() { echo "$INFO"; }
source=da0
"""
        for disk, geom, mounts, allowed in [
            ("ada2", info, "", True),
            ("ada2", info, "/dev/ada20p1 /tmp ufs rw 1 1", True),
            ("ada2", info, "/dev/ada2p1 /tmp ufs rw 1 1", False),
            ("ada2", info.replace("r0w0e0", "r1w0e1"), "/dev/ufs/home /home ufs ro 1 1", False),
            ("ada2", info.replace("4294967296", "4294967295"), "", False),
            ("ada2", info.replace("512", "4096"), "", False),
            ("da0", info.replace("ada2", "da0"), "", False),
            ("ada2p1", info.replace("ada2", "ada2p1"), "", False),
            ("vtbd0", info, "", False),
        ]:
            result = subprocess.run(["sh", "-s"], input=shell + function + '\neligible "$DISK"\n',
                                    env={"MOUNTS": mounts, "INFO": geom, "DISK": disk},
                                    text=True, capture_output=True)
            self.assertEqual(result.returncode == 0, allowed, result.stderr)

    def test_usb_source(self):
        self.check_source(interactive.SCRIPT.read_text(),
                          "/dev/ufs/SwiftBSD_Setup / ufs ro,noatime 1 1",
                          "ufs/SwiftBSD_Setup N/A da2s2a", "da2", ["da2p2", "da2s2", "cd0"])

    def test_optical_source(self):
        optical = interactive_iso.optical_script(interactive.SCRIPT.read_bytes())
        self.check_source(optical.decode(), "/dev/iso9660/SWIFTBSD_SETUP / cd9660 ro 0 0",
                          "iso9660/SWIFTBSD_SETUP N/A cd0", "cd0", ["cd1", "da0", "da2s2a"])

    def check_source(self, script, root, label, source, invalid):
        # Exercise just the identity check with simulated FreeBSD metadata.
        function = script[script.index("source_disk()"):script.index("eligible()")]
        prefix = label.rsplit(" ", 1)[0]
        for mounts, labels, expected in [
            (root, label, source),
            (root, "", None),
            (root, label + "\n" + label, None),
            *((root, f"{prefix} {name}", None) for name in invalid),
            (root.replace(" ro", " rw"), label, None),
            (root + "\n/dev/ada1p2 /mnt ufs rw 1 1", label, None),
        ]:
            shell = '''mount() { printf '%s\\n' "$MOUNTS"; }
geom() { printf '%s\\n' "$LABELS"; }
'''
            result = subprocess.run(["sh", "-s"], input=shell + function + "\nsource_disk\n",
                                    env={"MOUNTS": mounts, "LABELS": labels},
                                    text=True, capture_output=True)
            self.assertEqual(result.returncode == 0, expected is not None, result.stderr)
            self.assertEqual(result.stdout.strip(), expected or "")


if __name__ == "__main__":
    unittest.main()
