"""Offline checks for the stopped-VM network repair. Never sends events to UTM."""
from pathlib import Path
import subprocess
import tempfile
import unittest


SCRIPT = Path(__file__).with_name("utm_network.applescript")
UTM = Path("/Applications/UTM.app")
# Use the installed scripting dictionary for record labels, with a mock VM and
# an in-memory save. Return the old configuration once to test delayed reads.
FIXTURE = """
        set adapter to {hardware:"e1000", mode:shared, address:"52:54:00:12:34:56", port forwards:{}, ¬
            isolate from host:false, host interface:"", vlan guest address:"", vlan guest address ipv6:"", ¬
            vlan dhcp start address:"", vlan dhcp end address:""}
        set original to {architecture:"x86_64", qemu additional arguments:{}, network interfaces:{adapter}}
        set mockVM to {name:"SwiftBSD", backend:qemu, status:stopped, configuration:original}
        set matches to {mockVM}
"""
SAVE = """
        set saved to planned
        set polls to 0
"""
POLL = """
            set polls to polls + 1
            if polls is 2 then set configuration of vm to saved
"""
RESULT = """
                set argsList to qemu additional arguments of saved
                return {polls, count of network interfaces of saved, argument string of item 1 of argsList, argument string of item 2 of argsList}
"""


def simulated_script():
    script = SCRIPT.read_text()
    substitutions = (
        ('tell application "/Applications/UTM.app"', 'using terms from application "/Applications/UTM.app"'),
        ("end tell", "end using terms from"),
        ("set matches to (every virtual machine whose name is requestedName)", FIXTURE),
        ("update configuration vm with planned", SAVE),
        ("delay 0.2", POLL),
        ('return "Enabled outbound NAT without forwarding ports. Start " & requestedName & " in UTM."', RESULT),
    )
    for old, new in substitutions:
        if script.count(old) != 1:
            raise AssertionError(f"Unexpected command in UTM helper. Review mock for {old}")
        script = script.replace(old, new)
    if "tell " in script or "update configuration" in script:
        raise AssertionError("Refusing to run a production command in the mock")
    return script


class RepairTests(unittest.TestCase):
    def test_only_network_fields_change(self):
        script = simulated_script()
        self.assertIn("return {network interfaces:{}, qemu additional arguments:", script)
        self.assertNotIn("hostfwd", script)
        self.assertNotIn("stop vm", script)
        self.assertNotIn("start vm", script)


@unittest.skipUnless(UTM.is_dir(), "The UTM scripting dictionary is required")
class AppleScriptTests(unittest.TestCase):
    def simulate(self, old="", new="", *, error=None):
        script = simulated_script()
        if old:
            self.assertEqual(script.count(old), 1)
            script = script.replace(old, new)
        result = subprocess.run(["/usr/bin/osascript", "-", "SwiftBSD"], input=script, capture_output=True, text=True)
        if error:
            self.assertNotEqual(result.returncode, 0)
            self.assertIn(error, result.stderr)
        else:
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(result.stdout.strip(),
                             "2, 0, -netdev user,id=swiftbsd, "
                             "-device virtio-net-pci,disable-modern=on,addr=0x06,netdev=swiftbsd,mac=52:54:00:12:34:56")

    def test_compile_only(self):
        with tempfile.TemporaryDirectory() as tmp:
            subprocess.run(["/usr/bin/osacompile", "-o", Path(tmp) / "repair.scpt", SCRIPT], check=True)

    def test_repair_preserves_mac_and_waits_for_confirmation(self):
        self.simulate()
        self.simulate('host interface:""', "host interface:missing value")
        self.simulate("if polls is 2", "if polls is 21", error="did not confirm")

    def test_refuse_wrong_vm(self):
        for old, new, error in (
            ("{mockVM}", "{}", "exact name"),
            ("{mockVM}", "{mockVM, mockVM}", "exact name"),
            ('name:"SwiftBSD"', 'name:"swiftbsd"', "exact VM name"),
            ("backend:qemu", "backend:apple", "QEMU VM"),
            ('architecture:"x86_64"', 'architecture:"aarch64"', "x86_64"),
            ("status:stopped", "status:started", "shut down"),
            ("status:stopped", "status:paused", "shut down"),
        ):
            with self.subTest(new=new):
                self.simulate(old, new, error=error)

    def test_refuse_custom_network_or_bad_address(self):
        for old, new, error in (
            ("{adapter}", "{}", "single default"),
            ("{adapter}", "{adapter, adapter}", "single default"),
            ('hardware:"e1000"', 'hardware:"virtio-net-pci"', "E1000"),
            ("mode:shared", "mode:bridged", "Shared Network"),
            ("port forwards:{}", "port forwards:{{host port:8000}}", "Custom network"),
            ("isolate from host:false", "isolate from host:true", "Custom network"),
            ('vlan guest address:""', 'vlan guest address:"10.0.5.0/24"', "subnet"),
            ("qemu additional arguments:{}", 'qemu additional arguments:{{argument string:"-nic none"}}', "arguments"),
            ("52:54:00:12:34:56", "52:54:00:12:34,56", "Invalid MAC"),
            ("52:54:00:12:34:56", "ff:ff:ff:ff:ff:ff", "unicast"),
        ):
            with self.subTest(new=new):
                self.simulate(old, new, error=error)
