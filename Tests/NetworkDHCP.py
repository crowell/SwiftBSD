#!/usr/bin/env python3
"""Check DHCP with a custom QEMU subnet on an installed login disk snapshot.

python3 -B Tests/NetworkDHCP.py --arch amd64 --nic e1000 disk.raw
python3 -B Tests/NetworkDHCP.py --arch amd64 --nic e1000 --second-e1000 disk.raw
python3 -B Tests/NetworkDHCP.py --arch amd64 --nic virtio --second-e1000 disk.raw
python3 -B Tests/NetworkDHCP.py --arch arm64 --accel hvf disk.raw
"""
import argparse
import os
from pathlib import Path
import re
import select
import subprocess
import sys
import time

from installed_packages import PCI_NETWORK, boot, command


def exercise(guest, interface, mac):
    def expect(marker, timeout):
        end = time.monotonic() + timeout
        reply = bytearray()
        while marker not in reply:
            wait = end - time.monotonic()
            if wait <= 0 or not select.select([guest.stdout], [], [], wait)[0]:
                raise TimeoutError(f"Guest did not reach {marker!r}")
            data = os.read(guest.stdout.fileno(), 8192)
            if not data:
                raise RuntimeError(f"Guest stopped before {marker!r}")
            sys.stdout.buffer.write(data)
            sys.stdout.buffer.flush()
            reply.extend(data)
            if len(reply) > 2 << 20 or b"FAIL " in reply:
                raise RuntimeError("Guest failure or excessive output")
        return bytes(reply).replace(b"\r", b"")

    def run(line, until=b"root@swiftbsd:~ # "):
        guest.stdin.write(line.encode("ascii") + b"\r")
        guest.stdin.flush()
        return expect(until, 30)

    def shutdown():
        run("/sbin/reboot -pq", b"System halted")
        if guest.wait(timeout=20):
            raise RuntimeError("QEMU shutdown failed")

    banner = expect(b"login: ", 180)
    state = b"IPv4 offline" if interface is None else b"IPv4 online"
    if (state not in banner or b"SwiftBSD | " not in banner
            or not re.search(rb" on / \((ufs|zfs), read/write\)", banner)):
        raise RuntimeError(f"Expected SwiftBSD console with writable native root and {state!r}")
    run("root")
    if interface is None:
        nic = run("/sbin/ifconfig -a")
        shutdown()
        if b"lo0:" not in nic or b"em0:" in nic or b"vtnet0:" in nic or b"No DHCP" in banner:
            raise RuntimeError("Ambiguous E1000 selection should leave only loopback before DHCP")
        return
    nic = run("/sbin/ifconfig " + interface)
    route = run("/sbin/route -n get default")
    resolv = run("cat /etc/resolv.conf")
    ping = run("/rescue/ping -4 -n -c 1 192.168.64.1")
    shutdown()
    if mac and b"ether " + mac.encode("ascii") not in nic:
        raise RuntimeError("Wrong PCI network device or MAC address")
    if b"inet 192.168.65.23 netmask 0xfffffe00 broadcast 192.168.65.255" not in nic:
        raise RuntimeError("Missing DHCP address, /23 mask or computed broadcast")
    if b"gateway: 192.168.64.1" not in route:
        raise RuntimeError("Missing DHCP default route")
    if not re.search(rb"(?m)^nameserver[ \t]+192\.168\.64\.53$", resolv):
        raise RuntimeError("Missing DHCP resolver")
    if b"bytes from 192.168.64.1:" not in ping:
        raise RuntimeError("Gateway did not answer across subnet boundary")


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--arch", required=True, choices=("amd64", "arm64"))
    parser.add_argument("--nic", default="virtio", choices=tuple(PCI_NETWORK))
    parser.add_argument("--second-e1000", action="store_true",
                        help="verify preferred VirtIO or refusal of two ambiguous E1000 devices")
    parser.add_argument("--qemu")
    parser.add_argument("--firmware", type=Path, default=os.getenv("QEMU_FIRMWARE"))
    parser.add_argument("--accel", choices=("tcg", "hvf"))
    parser.add_argument("image", type=Path)
    args = parser.parse_args()
    if (args.nic == "e1000" or args.second_e1000) and args.arch != "amd64":
        parser.error("e1000 requires an amd64 guest")
    args.controller = None
    disk = boot.source(args.image)
    before = boot.fingerprint(disk.stat())
    argv = command(args, disk)
    # Guest and router differ in their third octet. This exposes any stale
    # assumptions of a /24 prefix. Only the emulated router receives a ping.
    argv[argv.index("user,id=net0")] = ("user,id=net0,net=192.168.64.0/23,host=192.168.64.1,"
                                         "dhcpstart=192.168.65.23,dns=192.168.64.53")
    interface = "vtnet0"
    mac = None
    if args.arch == "amd64":
        index = argv.index(PCI_NETWORK[args.nic])
        mac = "52:54:00:b0:00:06"
        if args.nic == "e1000":
            interface = None if args.second_e1000 else "em0"
            mac = "52:54:00:b0:00:03"
        argv[index] += ",mac=" + mac
        if args.second_e1000:
            argv += ["-netdev", "user,id=net1", "-device",
                     "e1000,addr=0x04,netdev=net1,mac=52:54:00:b0:00:04"]
    try:
        with subprocess.Popen(argv, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                              stderr=subprocess.STDOUT) as guest:
            try:
                exercise(guest, interface, mac)
            finally:
                if guest.poll() is None:
                    guest.kill()
    finally:
        if boot.fingerprint(disk.stat()) != before:
            raise RuntimeError("The source disk changed during the test")
    if interface is None:
        print("PASS amd64 ambiguous E1000 devices left offline")
    else:
        print(f"PASS {args.arch} {interface} DHCP, routing, DNS and gateway on a /23 subnet")


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, RuntimeError, subprocess.SubprocessError) as error:
        sys.exit(str(error))
