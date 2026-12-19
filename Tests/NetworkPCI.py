"""Exercise legacy virtio-net selection under amd64 QEMU TCG."""
import os
import select
import subprocess
import sys
import time


def mac(slot):
    return f"52:54:00:12:34:{slot:02x}"


def boot(slots, selected, *, modern=False):
    command = sys.argv[1:]
    mode = "disable-legacy=on" if modern else "disable-modern=on"
    for slot in slots:
        command += ["-netdev", f"user,id=net{slot}", "-device",
                    f"virtio-net-pci,{mode},addr={slot},netdev=net{slot},mac={mac(slot)}"]
    if not slots:
        command += ["-nic", "none"]
    print(f"Checking {mode} slots {slots}, expecting slot {selected}", flush=True)
    output = bytearray()
    deadline = time.monotonic() + 60
    with subprocess.Popen(command, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          stderr=subprocess.STDOUT) as guest:
        try:
            while time.monotonic() < deadline:
                if not select.select([guest.stdout], [], [], 1)[0]:
                    continue
                chunk = os.read(guest.stdout.fileno(), 4096)
                output.extend(chunk)
                if not chunk or b"FAIL " in output or len(output) > 1 << 20:
                    break
                if b"RETURN for /bin/sh:" in output:
                    script = b"\n"
                    if selected is not None:
                        script += b"/sbin/ifconfig vtnet0\n/rescue/ping -4 -n -c 1 10.0.2.2\n"
                    output.extend(guest.communicate(script + b"/sbin/reboot -pq\n", timeout=30)[0])
                    break
        finally:
            if guest.poll() is None:
                guest.kill()
    sys.stdout.buffer.write(output)
    expected = [b"IPv4 offline"] if selected is None else [
        b"IPv4 online", mac(selected).encode(), b"inet 10.0.2.15", b"64 bytes from 10.0.2.2:"]
    expected.append(b"System halted")
    if guest.returncode or b"FAIL " in output or not all(token in output for token in expected):
        sys.exit(f"Unexpected network selection for slots {slots}")


if __name__ == "__main__":
    boot((3,), 3)
    boot((3, 6), 6)
    boot((3, 4), None)
    boot((3,), None, modern=True)
    boot((), None)
