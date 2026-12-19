"""Offline checks for bsdinstall's native Xfce files and VM device layout."""
import io
from pathlib import Path
import runpy
import struct
import tarfile
import tempfile
import unittest
from unittest.mock import patch

import desktop_boot
import desktop_payload as payload

native = payload.NATIVE
base = native["base"]


def image(machine=183, omit=None):
    stream = io.BytesIO()
    stream.write(bytes(base["HEADER"].size))
    nodes = {}

    def add(name, content=None):
        if name == omit or name in nodes:
            return
        if name != b"/":
            add(base["parent"](name))
        info = tarfile.TarInfo("." if name == b"/" else "." + name.decode())
        if content is None:
            info.type = tarfile.DIRTYPE
            content = b""
        else:
            stream.write(bytes(-stream.tell() % 4096))
        nodes[name] = base["Node"](info, stream.tell(), len(content))
        stream.write(content)

    for path in sorted(payload.REQUIRED | set(native["CONFIG"]) |
                       {b"/bin/sh", b"/etc/hosts", b"/usr/share/keys/pkg/trusted/foo"}):
        add(path, b"sample " + path)
    base["finish"](machine, nodes, stream)
    return stream.getvalue()


class DesktopTests(unittest.TestCase):
    def test_native_manifest(self):
        for _, machine in payload.MACHINES.values():
            data = image(machine)
            manifest = native["layout"](data, desktop=True)
            cut, = struct.unpack_from("<I", manifest)
            table = native["HEADER"].unpack_from(manifest, 4)[4]
            self.assertIn(b"sample /etc/hosts", manifest)
            self.assertNotIn(b"sample /usr/local/bin/dillo", manifest)
            _, _, records = native["entries"](manifest[4:4+cut] + bytes(table-cut) + manifest[4+cut:])
            for path in (b"/usr/share/keys/pkg/trusted/foo", b"/usr/local/bin/dillo",
                         b"/packages/pkg-static", b"/etc/rc.local"):
                self.assertGreaterEqual(dict(records)[path][10], cut)

    def test_regular_files_only(self):
        with tempfile.TemporaryDirectory() as temp, patch.object(payload, "ROOT", Path(temp)):
            staged = Path(temp) / ".build/xfce/aarch64/xfce-boot.img"
            staged.parent.mkdir(parents=True)
            staged.write_bytes(image())
            buf = io.BytesIO()
            with tarfile.open(fileobj=buf, mode="w") as dist:
                payload.add_desktop(dist, "arm64")
            buf.seek(0)
            with tarfile.open(fileobj=buf, mode="r") as dist:
                expected = {path[1:].decode().replace("usr/local/", "boot/swiftbsd-local/", 1): path
                            for path in payload.REQUIRED}
                self.assertEqual(set(dist.getnames()), set(expected))
                for entry in dist:
                    self.assertTrue(entry.isfile())
                    self.assertEqual(dist.extractfile(entry).read(), b"sample " + expected[entry.name])

    def test_efi_paths(self):
        self.assertEqual(payload.installed_path(b"/packages/pkg-static"), b"/packages/pkg-static")
        self.assertEqual(payload.installed_path(b"/usr/local/bin/app"), b"/boot/swiftbsd-local/bin/app")
        root = b"/usr/local/" + b"sub/" * 250
        name = root + b"a" * (1013 - len(root))
        self.assertEqual(len(payload.installed_path(name)), 1023)
        with self.assertRaisesRegex(ValueError, "EFI boot reader"):
            payload.installed_path(name + b"x")

    def test_invalid_payload(self):
        original = image()
        with self.assertRaises(ValueError):
            payload.collect(original, 62)
        with self.assertRaises(ValueError):
            payload.collect(image(omit=b"/usr/local/bin/dillo"), 183)
        _, table, entries = native["entries"](original)
        for index, (path, row) in enumerate(entries):
            if path != b"/usr/local/bin/dillo":
                continue
            for field, value in ((2, row[2] | 0o4000), (10, table), (7, 1)):
                damaged, fields = bytearray(original), list(row)
                fields[field] = value
                native["ENTRY"].pack_into(damaged, table + index * native["ENTRY"].size, *fields)
                with self.assertRaises(ValueError):
                    payload.collect(bytes(damaged), 183)
        with self.assertRaises(ValueError):
            payload.collect(original.replace(b"/usr/local/bin/dillo", b"/usr/local/../adillo"), 183)

    def test_boot_profile(self):
        command = runpy.run_path(str(desktop_boot.ROOT / "Arch/uefi/smoke-packages.py"))["command"]
        for arch, accel in (("arm64", "tcg"), ("arm64", "hvf"), ("amd64", "tcg")):
            disk = Path("installed.raw")
            args = desktop_boot.options(arch, None, "qemu", Path("fw"), disk, accel, "raw")
            cmd = command(args, Path("."), disk)
            self.assertEqual(cmd[cmd.index("-smp") + 1], "1")
            args.cpus = 4
            cmd = command(args, Path("."), disk)
            self.assertEqual(cmd[cmd.index("-smp") + 1], "4")
            self.assertIn("user,id=net0,restrict=on", cmd)
            self.assertIn("if=none,id=storage,format=raw,file=installed.raw", cmd)
            self.assertIn("ramfb", cmd)
            self.assertIn("serial=SwiftBSD-root,bootindex=1", " ".join(map(str, cmd)))
            if arch == "amd64":
                self.assertIn("addr=0x05", " ".join(map(str, cmd)))
                self.assertIn("addr=0x06", " ".join(map(str, cmd)))
            else:
                self.assertIn("virtio-mmio.force-legacy=true", cmd)
            self.assertIn("user,id=net0", command(args, Path("."), disk, interactive=True))

    def test_amd64_controllers(self):
        command = runpy.run_path(str(desktop_boot.ROOT / "Arch/uefi/smoke-packages.py"))["command"]
        disk = Path("private.qcow2")
        for name, device in (("ahci", "ide-hd,bus=ahci.0"), ("nvme", "nvme,addr=0x05")):
            args = desktop_boot.options("amd64", None, "qemu", Path("fw"), disk, "tcg",
                                        "qcow2", controller=name)
            for interactive in (False, True):
                with self.subTest(controller=name, interactive=interactive):
                    cmd = command(args, Path("."), disk, interactive=interactive)
                    self.assertIn(device + ",drive=storage,serial=IntelTestDisk,bootindex=1", cmd)
                    self.assertEqual("ich9-ahci,id=ahci,addr=0x05" in cmd, name == "ahci")
                    self.assertIn("if=none,id=storage,format=qcow2,file=private.qcow2", cmd)
                    self.assertIn("virtio-net-pci,disable-modern=on,addr=0x06,netdev=net0", cmd)
                    self.assertNotIn("virtio-blk", " ".join(map(str, cmd)))
            args.arm64 = True
            with self.assertRaises(ValueError):
                command(args, Path("."), disk)
            args.arm64 = False
            args.installed = None
            with self.assertRaises(ValueError):
                command(args, Path("."), disk)


if __name__ == "__main__":
    unittest.main()
