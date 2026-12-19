"""Offline checks for reference image selection. No guest or downloads."""
from pathlib import Path
import runpy
import tarfile
import tempfile
import unittest
from unittest.mock import patch

import reference
import smp_reference


class ReferenceTests(unittest.TestCase):
    def test_cpu_count_is_opt_in(self):
        for arch in reference.RELEASE:
            args = (arch, "qemu", Path("fw"), Path("disk"), Path("tar"), "tcg")
            default = reference.command(*args)
            self.assertEqual(default[default.index("-smp") + 1], "1")
            for n in range(1, 5):
                command = reference.command(*args, cpus=n)
                self.assertEqual(command[command.index("-smp") + 1], str(n))
                self.assertEqual(command[command.index("-nic") + 1], "none")
            for n in (0, 5):
                with self.assertRaises(ValueError):
                    reference.command(*args, cpus=n)

    def test_smp_result(self):
        log = b"smp available=4\nsmp elapsed-us=42\nsmp probe passed\n"
        self.assertEqual(smp_reference.elapsed(log, 4), 42)
        with self.assertRaisesRegex(RuntimeError, "2 CPUs"):
            smp_reference.elapsed(log, 2)
        for bad in (log + log, log.replace(b"42", b"0"), log.replace(b"42", b"bad")):
            with self.assertRaises(RuntimeError):
                smp_reference.elapsed(bad, 4)

    def test_smp_timings(self):
        first = b"smp file loop cpu=0 rounds=64 mean-ns=100\n"
        last = b"smp file loop cpu=3 rounds=64 mean-ns=200\n"
        pipe = b"smp pipe roundtrip rounds=128 mean-ns=300\nsmp pipe roundtrip passed\n"
        files = b"smp mutable workers=4 rounds=128 elapsed-us=400\n"
        rings = b"smp rings workers=4 rounds=128 elapsed-us=500\n"
        shared = b"smp shared offset passed\n"
        parallel = files + rings + shared
        expected = {"mutable": 400, "rings": 500}
        single = first + pipe + parallel.replace(b"workers=4", b"workers=1")
        self.assertEqual(smp_reference.timings(single, 1), ([(0, 100)], 300, expected))
        log = first + last + pipe + parallel
        self.assertEqual(smp_reference.timings(log, 4), ([(0, 100), (3, 200)], 300, expected))
        for bad in (log.replace(last, b""), log + pipe, log.replace(b"300", b"0"),
                    log.replace(b"cpu=3", b"cpu=2"), log.replace(b"128", b"1"),
                    log.replace(b"roundtrip passed", b"roundtrip failed"),
                    log.replace(shared, b""), log + rings, log + files,
                    log.replace(b"400", b"0"), log.replace(b"500", b"0"),
                    log.replace(b"workers=4", b"workers=1"), log.replace(files, b""),
                    log.replace(rings, b"")):
            with self.subTest(log=bad), self.assertRaises(RuntimeError):
                smp_reference.timings(bad, 4)

    def test_network_is_opt_in(self):
        for cpu in reference.RELEASE:
            args = (cpu, "qemu", Path("firmware"), Path("disk"), Path("payload"), "tcg")
            offline = reference.command(*args)
            online = reference.command(*args, online=True)
            self.assertEqual(offline[offline.index("-nic") + 1], "none")
            self.assertEqual(online[online.index("-nic") + 1], "user,model=virtio-net-pci")
            large = reference.command(*args, memory_mib=8192)
            self.assertEqual(large[large.index("-nic") + 1], "none")
            self.assertEqual(large[large.index("-m") + 1], "8192M")
            self.assertEqual(offline[offline.index("-m") + 1], "1536M")
            for command in offline, online, large:
                self.assertIn("file=disk,if=virtio,format=raw,snapshot=on", command)
                self.assertIn("file=payload,if=virtio,format=raw,readonly=on", command)

    def test_rpc_service_isolation(self):
        with tempfile.TemporaryDirectory() as root:
            path = Path(root) / "probes.tar"

            def script(*names):
                reference.payload(path, dict.fromkeys(names, b"elf"))
                with tarfile.open(path) as archive:
                    return archive.extractfile("run.sh").read()

            ordinary = script("ifoff", "rpc")
            self.assertLess(ordinary.index(b"BEGIN rpc "), ordinary.index(b"BEGIN ifoff "))
            self.assertNotIn(b"/usr/sbin/rpcbind", ordinary)
            networking = script("sctp", "rpc", "ifoff")
            self.assertLess(networking.index(b"EXIT rpc "), networking.index(b"ifconfig lo0"))
            self.assertLess(networking.index(b"kldload -n sctp"), networking.index(b"BEGIN sctp "))
            service = script("nlm")
            self.assertLess(service.index(b"/usr/sbin/rpcbind"), service.index(b"/usr/sbin/rpc.statd"))
            self.assertLess(service.index(b"/usr/sbin/rpc.statd"), service.index(b"BEGIN nlm "))
            with self.assertRaisesRegex(ValueError, "separately"):
                script("nlm", "rpc")

    def test_library_traces_are_per_program(self):
        suite = runpy.run_path(str(reference.ROOT / "Tests/threads.py"))
        good = b"\tlibc.so.7 => /lib/libc.so.7 (0x200000)\r\n"
        traces = b"".join(f"# LD_TRACE_LOADED_OBJECTS=1 {path} -?\r\n".encode() +
                          good + f"# echo linked-{path}=$?\r\nlinked-{path}=0\r\n".encode()
                          for path in suite["LINK_TARGETS"])
        verify = suite["verify_links"]
        verify(traces)
        with self.assertRaisesRegex(SystemExit, "ypxfr"):
            verify(traces.replace(good, b"", 1))
        with self.assertRaisesRegex(SystemExit, "ypxfr"):
            verify(traces.replace(good, good + b"libextra => not found\r\n", 1))

    @patch.object(reference, "programs")
    def test_stale_abi(self, programs):
        image = Path("abi.img")
        names = sorted(p.stem for p in (reference.ROOT / "Tests/abi").glob("*.c"))
        programs.return_value = dict.fromkeys(names, b"elf")
        self.assertEqual(set(reference.select_probes("amd64", [image], [])), set(names))
        del programs.return_value[names[-1]]
        programs.return_value["obsolete"] = b"old"
        with self.assertRaisesRegex(ValueError, f"missing .*{names[-1]}.*unexpected .*obsolete"):
            reference.select_probes("amd64", [image], [])
        subset = reference.select_probes("amd64", [image], [names[0]])
        self.assertEqual(subset, {names[0]: b"elf"})
        with self.assertRaisesRegex(ValueError, "missing probes"):
            reference.select_probes("amd64", [image], [names[-1]])

    @patch.object(reference, "programs")
    def test_extra_volume(self, programs):
        images = [Path("threads.img"), Path("ipc.img")]
        programs.side_effect = [{"pthread": b"elf"}, {"rights": b"elf", "pty": b"elf"}]
        with self.assertRaisesRegex(ValueError, "missing .*socketat"):
            reference.select_probes("arm64", images, [])


if __name__ == "__main__":
    unittest.main()
