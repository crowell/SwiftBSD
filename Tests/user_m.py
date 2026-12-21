"""Run independent Swift programs over QEMU UART, or explicitly selected USB."""
import argparse
import os
from pathlib import Path
import re
import select
import socket
import subprocess
import sys
import tempfile
import termios
import time
import tty

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Tools"))
from xiao_upload import PROMPT, exchange, serial, upload


def match(expr, data):
    result = re.fullmatch(expr, data)
    if not result:
        raise RuntimeError(f"expected {expr!r}, got {data[:256]!r}")
    return result


def guest_prompt(fd, data, prompt=b"bsd# "):
    buf = bytearray()
    deadline = time.monotonic() + 10
    pending = data
    while pending:
        if not select.select([], [fd], [], max(0, deadline - time.monotonic()))[1]:
            raise RuntimeError("guest console write timed out")
        try:
            count = os.write(fd, pending)
        except BlockingIOError:
            continue
        if not count:
            raise RuntimeError("guest console closed")
        pending = pending[count:]
    while len(buf) < 4096 and not buf.endswith(prompt):
        if not select.select([fd], [], [], max(0, deadline - time.monotonic()))[0]:
            break
        try:
            chunk = os.read(fd, 4096)
        except BlockingIOError:
            continue
        if not chunk:
            break
        buf.extend(chunk)
    if not buf.endswith(prompt):
        raise RuntimeError(f"guest prompt missing after {data!r}: {buf[-200:]!r}")
    return bytes(buf[:-len(prompt)])


def install_apps(command, folder):
    match(rb"bin  dev  flash  proc  (?:rescue  )?tmp", command(b"ls /"))
    for app in ("hello", "probe", "ticker"):
        image = (folder / f"{app}.elf").read_bytes()
        upload(command, f"/bin/{app}", image)
        print(f"Uploaded /bin/{app} ({len(image)} bytes)")


def demos(command, folder):
    install_apps(command, folder)
    reply = command(b"./hello")
    match(rb"hello from Swift, pid (\d+)\r\nread back /tmp/hello.txt: hello from Swift\r\n"
          rb"uptime: \d+\r\n\[\1\] exit 0", reply)
    print(reply.decode("ascii"))
    command(b"cat /tmp/hello.txt", b"hello from Swift")
    for _ in range(2):  # each run consumes all five file descriptors
        match(rb"syscall checks passed\r\n\[\d+\] exit 0", command(b"run /bin/probe"))
    print("Unprivileged PSP, syscall validation and descriptor cleanup passed")

    pid = match(rb"\[(\d+)\] /bin/ticker", command(b"./ticker &"))[1]
    try:
        command(b"run hello", b"run: user slot busy")
        command(b"ble on", b"ble: stop user job first")
        status = command(b"cat /proc/" + pid + b"/status")
        match(rb"Pid: " + pid + rb"\r\nName: user\r\nState: \w+\r\nRuns: \d+\r\nWork: \d+", status)
        start = None
        deadline = time.monotonic() + 4
        while time.monotonic() < deadline:
            time.sleep(0.06)
            data = command(b"cat /tmp/ticks")
            if not data.isdigit():  # between open/truncate and write
                continue
            if start is None:
                start = int(data)
            elif int(data) > start:
                print(f"Background ticker (PID {int(pid)}) advanced from {start} to {int(data)}")
                break
        else:
            raise RuntimeError("ticker did not progress")
    finally:
        command(b"kill " + pid, b"killed")
    command(b"last", b"[" + pid + b"] killed")
    command(b"cat /proc/" + pid + b"/status", b"vfs: not found")


def qemu_tests(command, folder, link):
    command(b"write /tmp/n hi", b"/tmp/n: 2 bytes")
    command(b"append /tmp/n !", b"/tmp/n: 3 bytes")
    command(b"cat /tmp/n", b"hi!")
    command(b"write /dev/led/red 1", b"/dev/led/red: 1 bytes")
    command(b"led", b"on")
    command(b"write /proc/uptime 0", b"vfs: read-only")
    command(b"upload begin /bin/hello 1 00000000", b"upload: ready")
    command(b"run hello", b"run: upload in progress")
    command(b"upload data 0 41", b"upload: 1")
    command(b"upload end", b"upload: CRC mismatch")
    match(rb"hello from Swift, pid [\s\S]+exit 0", command(b"/bin/hello"))
    upload(command, "/bin/invalid", b"not ELF")
    command(b"run invalid", b"run: invalid ARM executable")
    upload(command, "/bin/fault", (folder / "fault.elf").read_bytes())
    fault = command(b"run fault")
    match(rb"\[\d+\] fault CFSR=0x00000082", fault)
    print(f"{fault.decode('ascii')} (expected MPU write fault)")
    command(b"last", fault)
    match(rb"syscall checks passed\r\n\[\d+\] exit 0", command(b"./probe"))

    # A CPU-bound kernel job must not prevent a user task from making calls.
    spin = match(rb"\[(\d+)\] spin", command(b"spin &"))[1]
    match(rb"hello from Swift, pid [\s\S]+exit 0", command(b"run hello"))
    command(b"kill " + spin, b"killed")
    link.sendall(b"run ticker\r")
    time.sleep(0.12)
    link.sendall(b"\x03")
    match(rb"run ticker\r\n\[\d+\] killed", read_prompt(link))

    # Only the disposable QEMU NOR model is formatted.
    command(b"fs format CONFIRM", b"fs: formatted")
    image = (folder / "hello.elf").read_bytes()
    upload(command, "/flash/hello", image)
    command(b"ls /flash", f"hello {len(image)}".encode())
    command(b"reboot")
    command(b"ls /bin", b"(empty)")
    command(b"ls /tmp", b"(empty)")
    command(b"fs status", b"fs: mounted")
    match(rb"hello from Swift, pid 3\r\n[\s\S]+\[3\] exit 0", command(b"/flash/hello"))
    print("Loaded and ran /flash/hello after guest reboot")


def read_prompt(link):
    data = bytearray()
    deadline = time.monotonic() + 5
    while len(data) < 4096 and not data.endswith(PROMPT):
        if not select.select([link], [], [], max(0, deadline - time.monotonic()))[0]:
            break
        chunk = link.recv(4096)
        if not chunk:
            break
        data.extend(chunk)
    if not data.endswith(PROMPT):
        raise RuntimeError(f"missing QEMU prompt, received {data[-200:]!r}")
    return bytes(data[:-len(PROMPT)]).removesuffix(b"\r\n")


def interact(link):
    """Send Ctrl-C to the guest. Reserve Ctrl-] for leaving the emulator."""
    fd = sys.stdin.fileno()
    saved = termios.tcgetattr(fd)
    print("Try ./hello, ./probe or ./ticker. Ctrl-C stops a foreground job. Ctrl-] exits.", flush=True)
    try:
        tty.setraw(fd)
        link.sendall(b"\r")
        while True:
            ready = select.select([fd, link], [], [])[0]
            if link in ready:
                output = link.recv(4096)
                if not output:
                    raise RuntimeError("QEMU closed its serial console")
                sys.stdout.buffer.write(output)
                sys.stdout.buffer.flush()
            if fd in ready:
                data = os.read(fd, 256)
                if not data or b"\x1d" in data:
                    break
                link.sendall(data)
    finally:
        termios.tcsetattr(fd, termios.TCSADRAIN, saved)
        print()


def qemu(argv, folder, interactive=False):
    local, remote = socket.socketpair()
    with local, remote, tempfile.TemporaryFile() as errors, subprocess.Popen(
            argv, stdin=remote, stdout=remote, stderr=errors) as guest:
        remote.close()
        try:
            match(rb"SwiftBSD-M armv7em Cortex-M4 QEMU MPS2-AN386\r\nType help for commands\.",
                  read_prompt(local))

            def command(line, expected=None):
                data = exchange(local.fileno(), line)
                if expected is not None and data != expected:
                    raise RuntimeError(f"{line!r} returned {data!r}, expected {expected!r}")
                return data

            if interactive:
                install_apps(command, folder)
                interact(local)
            else:
                demos(command, folder)
                qemu_tests(command, folder, local)
        finally:
            guest.terminate()
            try:
                guest.wait(timeout=2)
            except subprocess.TimeoutExpired:
                guest.kill()
                guest.wait()
            errors.seek(0)
            for line in errors:
                if b"terminating on signal 15" not in line:
                    sys.stderr.buffer.write(line)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--dir", type=Path, default=Path(".build/swiftbsd-m/user"))
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--port", help="XIAO USB serial port (RAM demos only)")
    mode.add_argument("--qemu", nargs=argparse.REMAINDER)
    mode.add_argument("--demo", nargs=argparse.REMAINDER)
    args = parser.parse_args()
    if args.demo is not None:
        if not sys.stdin.isatty():
            parser.error("the interactive demo needs a terminal")
        qemu(args.demo, args.dir, interactive=True)
    elif args.port:
        with serial(args.port) as send:
            send(b"ble status", b"ble: off, queued 0, dropped 0")
            demos(send, args.dir)
        print("SwiftBSD-M USB userspace passed")
    else:
        qemu(args.qemu, args.dir)
        print("SwiftBSD-M QEMU VFS, ELF loading, SVC and MPU tests passed")
