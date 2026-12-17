"""Run the real FreeBSD shell with a bounded wait for serial output."""
import os
import select
import subprocess
import sys
import time

command = b'echo "shell=$((13*7))"\n/rescue/echo external\n/bin/ls /\n/bin/cat /etc/motd\necho status=$?\nexit 0\n'
with subprocess.Popen(sys.argv[1:], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                      stderr=subprocess.STDOUT) as guest:
    output = b""
    sent = False
    deadline = time.monotonic() + 90
    try:
        while time.monotonic() < deadline:
            if not select.select([guest.stdout], [], [], 1)[0]:
                continue
            block = os.read(guest.stdout.fileno(), 4096)
            if not block:
                break
            sys.stdout.buffer.write(block)
            sys.stdout.buffer.flush()
            output += block
            if not sent and b"$ " in output:
                guest.stdin.write(command)
                guest.stdin.flush()
                sent = True
        status = guest.wait(timeout=2)
    finally:
        if guest.poll() is None:
            guest.kill()
    lines = output.replace(b"\r", b"").splitlines()
    if (status or b"FAIL" in output or lines.count(b"exit=0x0") != 3
            or b"/bin/sh via ld-elf.so.1" not in output):
        sys.exit("Unexpected guest exit")
    for expected in (b"hello SwiftBSD", b"FreeBSD shell", b"42", b"/", b"shell=91", b"external",
                     b"etc", b"rescue", b"Welcome to SwiftBSD.", b"status=0"):
        if expected not in lines:
            sys.exit("Missing guest output " + repr(expected))
