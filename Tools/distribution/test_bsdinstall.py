"""Offline tests for bsdinstall media preparation and publication."""
from argparse import Namespace
from contextlib import redirect_stdout
import hashlib
import io
import os
from pathlib import Path
import struct
import subprocess
import tarfile
import tempfile
import unittest
from unittest.mock import patch

import bsdinstall as installer
import boot_installed as launcher


def pe(arch):
    data = bytearray(512)
    data[:2] = b"MZ"
    struct.pack_into("<I", data, 60, 64)
    struct.pack_into("<4sHH12xHHH", data, 64, b"PE\0\0", installer.MACHINE[arch], 1, 112, 2, 0x20b)
    struct.pack_into("<H", data, 64 + 24 + 68, 10)
    return bytes(data)


class InstallTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()
        self.app = self.root / "loader.efi"
        self.app.write_bytes(pe("amd64"))
        self.output = self.root / "new.raw"
        self.base = self.root / "base.txz"
        self.base.write_bytes(b"sample archive")

    def test_efi_machine_and_subsystem(self):
        for arch, other in (("amd64", "arm64"), ("arm64", "amd64")):
            self.app.write_bytes(pe(arch))
            self.assertEqual(installer.application(self.app, arch), pe(arch))
            with self.assertRaises(ValueError):
                installer.application(self.app, other)
            for damaged in (pe(arch)[:120], bytes(512), pe(arch)[:156] + bytes(356)):
                self.app.write_bytes(damaged)
                with self.assertRaises(ValueError):
                    installer.application(self.app, arch)

    def test_offline_base_must_match_pin(self):
        with patch.object(installer.reference, "BUILD", self.root):
            with self.assertRaisesRegex(ValueError, "SHA-256 mismatch"):
                installer.base_archive("arm64", False)
            with self.assertRaisesRegex(ValueError, "Missing"):
                installer.base_archive("amd64", False)

    def test_distributions(self):
        for arch, fs in (("amd64", "ufs"), ("arm64", "zfs")):
            bundle = self.root / "payload.tar"
            digest = hashlib.sha256(self.base.read_bytes()).hexdigest()
            installer.payload(bundle, arch, fs, self.base, digest, pe(arch))
            with tarfile.open(bundle, "r") as tar:
                self.assertEqual(tar.getnames(), ["dist/base.txz", "dist/swift.tar", "run.sh"])
                self.assertTrue(all(member.isfile() for member in tar))
                swift = tar.extractfile("dist/swift.tar").read()
                script = tar.extractfile("run.sh").read().decode("ascii")
            with tarfile.open(fileobj=io.BytesIO(swift), mode="r") as tar:
                self.assertEqual(tar.getnames(), ["boot/SwiftBSD.efi"])
                self.assertEqual(tar.extractfile("boot/SwiftBSD.efi").read(), pe(arch))
            self.assertIn(installer.PLAN[fs], script)
            self.assertIn("/usr/freebsd-dist/MANIFEST", script)
            self.assertIn("/boot/efi/efi/boot/" + installer.BOOT[arch], script)
            self.assertIn("swiftbsd-native > /etc/hostname", script)
            self.assertLess(script.index("mv /boot/loader.efi /boot/loader.freebsd.efi"),
                            script.index("cp /boot/SwiftBSD.efi /boot/loader.efi"))
            self.assertNotIn(str(self.root), script)
            for sha in (digest, hashlib.sha256(swift).hexdigest(), hashlib.sha256(pe(arch)).hexdigest()):
                self.assertIn(sha, script)
        with self.assertRaises(ValueError):
            installer.plan("amd64", "ufs", digest, "/dev/ada0")

    def run_pkg_setup(self):
        # fsync(1) ships with the FreeBSD installer and may be absent on the host.
        script = "set -e\nfsync() { test -s \"$1\"; }\n" + installer.CONSOLE_PKG
        subprocess.run(["sh", "-c", script], cwd=self.root, check=True)

    def test_console_pkg_config_only_when_absent(self):
        for fs in ("ufs", "zfs"):
            for arch in ("amd64", "arm64"):
                self.assertIn(installer.CONSOLE_PKG, installer.plan(arch, fs, "hash"))
                self.assertNotIn(installer.CONSOLE_PKG, installer.plan(arch, fs, "hash", desktop=True))
        conf = self.root / "usr/local/etc/pkg.conf"
        self.run_pkg_setup()
        self.assertEqual(conf.read_bytes(), b"PKG_RWHICH_DATABASE: no\n")
        self.assertEqual(conf.stat().st_mode & 0o777, 0o644)
        conf.write_bytes(b"PKG_RWHICH_DATABASE: yes\n")
        self.run_pkg_setup()
        self.assertEqual(conf.read_bytes(), b"PKG_RWHICH_DATABASE: yes\n")

    def test_console_pkg_config_preserves_links(self):
        outside = self.root / "outside"
        (self.root / "usr/local/etc").mkdir(parents=True)
        (self.root / "usr/local/etc/pkg.conf").symlink_to(outside)
        self.run_pkg_setup()
        self.assertFalse(outside.exists())
        (self.root / "usr/local").rename(self.root / "original")
        (self.root / "usr/local").symlink_to(outside)
        with self.assertRaises(subprocess.CalledProcessError):
            self.run_pkg_setup()
        self.assertFalse(outside.exists())

    def test_reject_existing_output_and_dangling_link(self):
        self.output.symlink_to(self.root / "missing")
        for path in (self.output, self.root, self.app):
            with self.assertRaises(FileExistsError):
                installer.destination(path)
        self.assertTrue(self.output.is_symlink())
        self.assertFalse((self.root / "missing").exists())
        with self.assertRaises(ValueError):
            installer.destination(self.root / "dir,format=raw" / "image")

    def test_startx_devices_same_disk(self):
        self.output.write_bytes(bytes(510) + b"\x55\xaaEFI PART" + bytes(504))
        for arch, accel in (("amd64", "tcg"), ("arm64", "hvf")):
            for interactive in (True, False):
                args = arch, "qemu", self.root, self.output, accel
                cli = launcher.boot_command(*args, writable=True, interactive=interactive)
                gui = launcher.boot_command(*args, writable=True, interactive=interactive, graphics=True)
                self.assertEqual([a for a in cli if str(a).startswith("file=")],
                                 [a for a in gui if str(a).startswith("file=")])
                self.assertEqual("-display" in gui, not interactive)
                self.assertIn("-serial", gui)
                self.assertEqual(gui[gui.index("-m") + 1], "3G" if arch == "arm64" else "3584M")
                self.assertIn("-nic", gui)
                for device in ("VGA", "ramfb", "virtio-keyboard-device", "virtio-tablet-device"):
                    self.assertNotIn(device, cli)
                    self.assertEqual(device in gui, (device == "VGA") == (arch == "amd64"))

    def test_installed_cpu_count(self):
        self.output.write_bytes(bytes(510) + b"\x55\xaaEFI PART" + bytes(504))
        for arch, accel in (("amd64", "tcg"), ("arm64", "tcg"), ("arm64", "hvf")):
            args = arch, "qemu", self.root, self.output, accel
            default = launcher.boot_command(*args)
            self.assertEqual(default[default.index("-smp") + 1], "1")
            for n in range(1, 5):
                cmd = launcher.boot_command(*args, writable=True, graphics=True, cpus=n)
                self.assertEqual(cmd.count("-smp"), 1)
                self.assertEqual(cmd[cmd.index("-smp") + 1], str(n))
            for n in (0, -1, 5, 1.0, True, "2"):
                with self.assertRaises(ValueError):
                    launcher.boot_command(*args, cpus=n)

    def test_usb_only_graphics_on_installed_disk(self):
        self.output.write_bytes(bytes(510) + b"\x55\xaaEFI PART" + bytes(504))
        for arch in ("amd64", "arm64"):
            args = arch, "qemu", self.root, self.output, "tcg"
            with self.assertRaises(ValueError):
                launcher.boot_command(*args, usb="utm")
            for mode in ("utm", "xhci"):
                argv = launcher.boot_command(*args, graphics=True, writable=True, usb=mode)
                self.assertNotIn("virtio-keyboard-device", argv)
                self.assertNotIn("virtio-tablet-device", argv)
                for name in ("tablet", "mouse", "kbd"):
                    self.assertEqual(argv.count(f"usb-{name},bus=usb-bus.0"), 1)
                if arch == "amd64":
                    self.assertIn("q35,vmport=off,i8042=off", argv)
                expected = ("qemu-xhci,id=usb-bus" if mode == "xhci" else
                            "nec-usb-xhci,id=usb-bus" if arch == "arm64" else "-usb")
                self.assertIn(expected, argv)

    def test_startx_defaults_survive_upgrade(self):
        home = self.root / "root"
        home.mkdir()
        script = "set -e\nfsync() { test -s \"$1\"; }\n" + installer.x11_defaults()
        for arch in ("amd64", "arm64"):
            for fs in ("ufs", "zfs"):
                plan = installer.plan(arch, fs, "hash")
                self.assertIn(installer.x11_defaults(), plan)
                self.assertNotIn(installer.x11_defaults(), installer.plan(arch, fs, "hash", desktop=True))
                subprocess.run(["sh", "-n"], input=plan.split("#!/bin/sh", 1)[1].encode(), check=True)
        subprocess.run(["sh", "-c", script], cwd=self.root, check=True)
        for leaf in (".xinitrc", ".xserverrc", ".xorg.conf"):
            self.assertEqual((home / leaf).read_bytes(),
                             (installer.TOOLS / "desktop/native" / leaf).read_bytes())
            self.assertEqual((home / leaf).stat().st_mode & 0o777, 0o644 if leaf.endswith("conf") else 0o700)
        (home / ".xinitrc").write_bytes(b"exec xterm\n")
        outside = self.root / "outside"
        (home / ".xserverrc").unlink()
        (home / ".xserverrc").symlink_to(outside)
        subprocess.run(["sh", "-c", script], cwd=self.root, check=True)
        self.assertFalse(outside.exists())
        self.assertEqual((home / ".xinitrc").read_bytes(), b"exec xterm\n")
        home.rename(self.root / "elsewhere")
        home.symlink_to(self.root / "elsewhere")
        with self.assertRaises(subprocess.CalledProcessError):
            subprocess.run(["sh", "-c", script], cwd=self.root, check=True)

    def test_boot_is_read_only(self):
        self.output.write_bytes(bytes(510) + b"\x55\xaaEFI PART" + bytes(504))
        for arch, fs, accel in (("amd64", "ufs", "tcg"), ("arm64", "zfs", "hvf")):
            with patch.object(installer.subprocess, "run") as run:
                installer.boot(arch, fs, "qemu", self.root, self.output, accel)
                argv = run.call_args.args[0]
                self.assertIn("--native-" + fs, argv)
                self.assertIn(f"file={self.output},format=raw,if=virtio,readonly=on", argv)
                self.assertEqual(argv[argv.index("-serial") + 1], "stdio")
                self.assertEqual(argv[argv.index("-nic") + 1], "none")
                if arch == "arm64":
                    self.assertIn("virtio-rng-device", argv)

    def test_native_login_demands_writable_root_in_snapshot(self):
        self.output.write_bytes(bytes(510) + b"\x55\xaaEFI PART" + bytes(504))
        with patch.object(installer.subprocess, "run") as run:
            installer.boot("arm64", "zfs", "qemu", self.root, self.output, "hvf", login=True)
            argv = run.call_args.args[0]
            self.assertIn("--native-rw-login-zfs", argv)
            self.assertIn("-snapshot", argv)
            self.assertIn("virtio-blk-device,drive=root,serial=SwiftBSD-root,bootindex=1", argv)
            self.assertIn("none", argv)

    def test_explicit_network_and_native_disk(self):
        self.output.write_bytes(bytes(510) + b"\x55\xaaEFI PART" + bytes(504))
        for arch, accel in (("amd64", "tcg"), ("arm64", "hvf")):
            for writable, network in ((False, True), (True, False), (True, True)):
                argv = launcher.boot_command(arch, "qemu", self.root, self.output, accel,
                                             writable=writable, network=network)
                self.assertEqual("user,id=net0" in argv, network)
                self.assertEqual("-nic" in argv, not network)
                self.assertFalse(any("hostfwd" in str(arg) for arg in argv))
                block = [arg for arg in argv if str(arg).startswith(f"file={self.output},")]
                self.assertEqual(len(block), 1)
                self.assertEqual("readonly=on" in block[0], not writable)
                self.assertEqual(any("serial=SwiftBSD-root" in str(arg) for arg in argv), writable)
                if writable and arch == "amd64":
                    self.assertTrue(any("addr=0x05,drive=root" in str(arg) for arg in argv))

    def test_amd64_controllers(self):
        self.output.write_bytes(bytes(510) + b"\x55\xaaEFI PART" + bytes(504))
        for name, prefix in (("ahci", "ide-hd,bus=ide.0"), ("nvme", "nvme,addr=0x07")):
            args = ("qemu", self.root, self.output, "tcg")
            with self.assertRaises(ValueError):
                launcher.boot_command("arm64", *args, writable=True, controller=name)
            with self.assertRaises(ValueError):
                launcher.boot_command("amd64", *args, controller=name)
            argv = launcher.boot_command("amd64", *args, writable=True, controller=name)
            self.assertIn(prefix + ",drive=root,serial=IntelTestDisk,bootindex=1", argv)
            self.assertFalse(any("virtio-blk" in str(arg) for arg in argv))

    def test_standalone_qcow2(self):
        for version in (2, 3):
            header = bytearray(1024)
            struct.pack_into(">4sI", header, 0, b"QFI\xfb", version)
            self.output.write_bytes(header)
            argv = launcher.boot_command("arm64", "qemu", self.root, self.output, "tcg", interactive=True)
            self.assertEqual(argv[argv.index("-serial") + 1], "mon:stdio")
            self.assertEqual(argv[argv.index("-nic") + 1], "none")
            self.assertIn(f"file={self.output},format=qcow2,if=virtio,readonly=on", argv)
            self.assertIn("virt,gic-version=2,acpi=off", argv)
        for offset, fmt, value in ((4, ">I", 1), (8, ">Q", 1024), (16, ">I", 8), (72, ">Q", 4)):
            damaged = bytearray(header)
            struct.pack_into(fmt, damaged, offset, value)
            self.output.write_bytes(damaged)
            with self.assertRaises(ValueError):
                launcher.disk_format(self.output)

    def test_reject_non_images_and_devices(self):
        self.output.symlink_to(os.devnull)
        for path in (self.output, self.root, self.base):
            with self.assertRaises(ValueError):
                launcher.boot_command("amd64", "qemu", self.root, path, "tcg")
        self.base.write_bytes(b"QFI\xfb")
        with self.assertRaisesRegex(ValueError, "Truncated"):
            launcher.disk_format(self.base)
        with self.assertRaisesRegex(ValueError, "commas"):
            launcher.boot_command("amd64", "qemu", self.root / "bad,option", self.base, "tcg")

    def test_arm64_acceleration(self):
        (self.root / "edk2-aarch64-code.fd").touch()
        with patch.object(launcher.platform, "system", return_value="Darwin"), \
                patch.object(launcher.platform, "machine", return_value="arm64"), \
                patch.object(launcher.shutil, "which", return_value="qemu"):
            self.assertEqual(launcher.runtime("arm64", firmware=self.root)[2], "hvf")
            self.assertEqual(launcher.runtime("arm64", firmware=self.root, accel="tcg")[2], "tcg")
            with self.assertRaisesRegex(ValueError, "TCG"):
                launcher.runtime("amd64", firmware=self.root, accel="hvf")

    def trial(self, after, *, desktop=False, gib=None):
        expected = (gib if gib is not None else (20 if desktop else 4)) << 30
        if desktop:
            # Use the synthetic boot manifest even on a host with built disks.
            from test_desktop_payload import image
            source = self.root / ".build/xfce/amd64/xfce-boot.img"
            source.parent.mkdir(parents=True, exist_ok=True)
            source.write_bytes(image(machine=62))
        args = Namespace(arch="amd64", fs="ufs", app=self.app, output=self.output, qemu="qemu",
                         fetch=False, accel="tcg", firmware=self.root, test=not desktop, login=False,
                         desktop=desktop, disk_gib=gib)
        for name in ("edk2-x86_64-code.fd", "edk2-i386-vars.fd"):
            (self.root / name).touch()

        def guest(arch, command, log, **kwargs):
            disk = log.parent / "disk.raw"
            self.assertTrue(disk.is_file())
            self.assertEqual(disk.stat().st_size, expected)
            with tarfile.open(log.parent / "payload.tar") as archive:
                script = archive.extractfile("run.sh").read().decode("ascii")
            self.assertIn(str(expected), script)
            self.assertEqual("install -d -m 700 /data/home /data/.swiftbsd /data/pkgdb /data/cache" in script,
                             desktop)
            self.assertNotIn("vtbd2p3", script)
            self.assertFalse(os.path.lexists(self.output))
            self.assertEqual(command[-1], f"file={disk},format=raw,if=virtio")
            self.assertNotIn(str(self.output), " ".join(map(str, command)))
            with disk.open("r+b") as target:
                target.seek(512)
                target.write(b"EFI PART")
                target.seek(512 + 72)
                target.write(struct.pack("<QII", 2, 128, 128))
                for i, name in enumerate(("efi", "ufs")):
                    target.seek(1024 + i * 128)
                    target.write(installer.PARTITION[name].bytes_le)
            return b"SWIFTBSD-PAYLOAD-OK\nSWIFTBSD-INSTALL-OK\n"

        with patch.object(launcher.shutil, "which", return_value="qemu"), \
                patch("desktop_payload.ROOT", self.root), \
                patch.object(installer, "base_archive", return_value=(self.base, "0" * 64)), \
                patch.object(installer.reference, "CACHE", self.root), \
                patch.object(installer.reference, "media", return_value=self.base), \
                patch.object(installer.reference, "run", side_effect=guest), \
                patch.object(installer, "boot", side_effect=after), redirect_stdout(io.StringIO()):
            installer.install(args)

    def test_desktop_root_geometry(self):
        self.trial(None, desktop=True)
        self.assertEqual(self.output.stat().st_size, 20 << 30)
        # A gap in the GPT is not proof that there are only two partitions.
        with self.output.open("r+b") as disk:
            disk.seek(1024 + 3 * 128)
            disk.write(installer.PARTITION["ufs"].bytes_le)
        with self.assertRaisesRegex(RuntimeError, "only an ESP"):
            installer.check_install(self.output, "ufs", b"SWIFTBSD-PAYLOAD-OK\nSWIFTBSD-INSTALL-OK\n", 20 << 30)

    def test_custom_desktop_geometry(self):
        self.trial(None, desktop=True, gib=72)
        self.assertEqual(self.output.stat().st_size, 72 << 30)

    def test_invalid_disk_geometries(self):
        for gib in (-1, 0, 3, 1 << 27):
            with self.assertRaisesRegex(ValueError, "at least 4 GiB"):
                self.trial(None, desktop=True, gib=gib)
            self.assertFalse(self.output.exists())

    def test_publish_after_checks(self):
        self.trial(lambda *args: self.assertFalse(self.output.exists()))
        self.assertEqual(self.output.stat().st_size, installer.SIZE)
        with self.assertRaisesRegex(RuntimeError, "partitions"):
            installer.check_install(self.output, "zfs", b"SWIFTBSD-PAYLOAD-OK\nSWIFTBSD-INSTALL-OK\n")
        with self.assertRaisesRegex(RuntimeError, "completion"):
            installer.check_install(self.output, "ufs", b"SWIFTBSD-PAYLOAD-OK\n")

    def test_failed_test_discards_private_disk(self):
        with self.assertRaisesRegex(RuntimeError, "boot failed"):
            self.trial(RuntimeError("boot failed"))
        self.assertFalse(self.output.exists())
        self.assertFalse(list(self.root.glob(".bsdinstall-*")))

    def test_late_file_creation_is_never_overwritten(self):
        with self.assertRaises(FileExistsError):
            self.trial(lambda *args: self.output.write_bytes(b"keep me"))
        self.assertEqual(self.output.read_bytes(), b"keep me")


if __name__ == "__main__":
    unittest.main()
