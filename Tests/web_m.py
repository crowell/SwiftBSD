"""Exercise the userspace HTTP server via QEMU Ethernet or a USB-connected XIAO."""
import argparse
import http.client
import json
from pathlib import Path
import socket
import subprocess
import sys
import tempfile
import time

from user_m import exchange, match, read_prompt, serial

BOARD = "192.168.7.2"
DASHBOARD = Path(__file__).resolve().parents[1] / "Userland/SwiftBSD-M/dashboard.html"
MODES = ("off", "on", "blink")


def check_web(command, host, port):
    real = host == BOARD

    def request(path, expected=200, method="GET", headers=None):
        # No HTTP proxy, redirection, cookies or connection reuse.
        conn = http.client.HTTPConnection(host, port, timeout=5)
        try:
            conn.request(method, path, headers=headers or {})
            response = conn.getresponse()
            data = response.read(32769)
            if response.status != expected:
                raise RuntimeError(f"{method} {path}: expected {expected}, got {response.status} {data[:100]!r}")
            if expected == 200:
                mime = "text/html" if path == "/" else "application/json"
                if response.headers.get_content_type() != mime:
                    raise RuntimeError(f"{path} expected {mime}, got {response.getheader('Content-Type')!r}")
            if len(data) > 32768:
                raise RuntimeError(f"{path} exceeded 32 KiB")
            return data
        finally:
            conn.close()

    def status():
        return json.loads(request("/api/status"))

    def announce(line):
        reply = command(line)
        print(reply.decode("ascii", errors="replace"), flush=True)
        return reply

    announce(b"web start")
    if b"web: running" not in announce(b"web status"):
        raise RuntimeError("web server failed to start")
    try:
        # The Mac may still be waiting for its DHCP lease after a USB reset.
        deadline = time.monotonic() + (30 if real else 8)
        while True:
            try:
                first = status()
                break
            except (OSError, http.client.HTTPException):
                if time.monotonic() >= deadline:
                    raise
                time.sleep(0.3)
        html = request("/")
        if html != DASHBOARD.read_bytes():
            raise RuntimeError(f"dashboard content mismatch ({len(html)} bytes received)")
        print(f"HTTP dashboard matched all {len(html)} bytes, D0 = {first['adc']}")
        if first["adc"] not in range(-1, 4096 if real else 0):
            raise RuntimeError("unexpected ADC value")
        names = {task["name"] for task in first["tasks"]}
        if not {"idle", "shell", "heartbeat"} <= names or not names & {"user", "httpd"}:
            raise RuntimeError(f"unexpected task list {names}")
        if not real:
            command(b"write /tmp/webtest hello")
            if {"path": "/tmp/webtest", "size": 5} not in status()["files"]:
                raise RuntimeError("new RAM file missing from dashboard")

        original = command(b"led").split()[0].decode("ascii")
        if MODES.index(original) != first["led"]:
            raise RuntimeError("initial LED mode differs between serial and HTTP")
        try:
            request("/missing", 404)
            request("/", 403, headers={"Host": "unknown.invalid"})
            rejected = "off" if original == "on" else "on"
            request("/api/led/" + rejected, 403, "POST")
            if status()["led"] != first["led"]:
                raise RuntimeError("rejected POST changed the LED")
            for mode in ("on", "off", "blink"):
                request("/api/led/" + mode, 204, "POST", {"X-SwiftBSD": "1"})
                if status()["led"] != MODES.index(mode) or command(b"led").split()[0] != mode.encode():
                    raise RuntimeError(f"failed to set LED {mode}")
        finally:
            # Restore over the independent console even if HTTP stops working.
            if command(b"led").split()[0] != original.encode():
                command(b"led " + original.encode())
        last = status()
        if last["led"] != first["led"] or any(first[k] == last[k] for k in ("ms", "rx", "tx")):
            raise RuntimeError("expected original LED and advancing counters")
        print("HTTP status, serial, request checks and LED control passed")
    finally:
        announce(b"web status")
    if not real:
        # Fill all file and job slots. The status response spans several
        # TCP segments and the service must still yield to other jobs.
        for i in range(31):
            path = b"/tmp/" + (f"{i:02d}" + "x" * 56).encode()
            match(path + b": 1 bytes", command(b"write " + path + b" x"))
        jobs = [match(rb"\[(\d+)\] spin", command(b"spin &"))[1] for _ in range(4)]
        full = status()
        if len(full["tasks"]) != 8 or len(full["files"]) != 32:
            raise RuntimeError("incomplete status at maximum capacity")
        for pid in jobs:
            match(b"killed", command(b"kill " + pid))
        running = next(t["pid"] for t in full["tasks"] if t["name"] == "httpd")
        match(b"killed", command(f"kill {running}".encode()))
        if b"web: off" not in command(b"web status"):
            raise RuntimeError("listener survived process exit")
        command(b"web start")
        if len(status()["tasks"]) != 4:
            raise RuntimeError("could not restart server")
        print("Full file and task tables, HTTP process cleanup and restart passed")
        if b"web: stopped" not in announce(b"web stop"):
            raise RuntimeError("web server failed to stop")
        match(b"PID NAME STATE RUNS WORK", command(b"jobs"))


def qemu(argv, check=None):
    with socket.socket() as reserved:
        reserved.bind(("127.0.0.1", 0))
        port = reserved.getsockname()[1]
    nic = ("user,restrict=on,net=192.168.7.0/24,host=192.168.7.1,dns=192.168.7.3,"
           f"hostfwd=tcp:127.0.0.1:{port}-{BOARD}:80")
    local, remote = socket.socketpair()
    with local, remote, tempfile.TemporaryFile() as errors, subprocess.Popen(
            argv + ["-nic", nic], stdin=remote, stdout=remote, stderr=errors) as guest:
        remote.close()
        try:
            match(rb"SwiftBSD-M armv7em Cortex-M4 QEMU MPS2-AN386\r\nType help for commands\.",
                  read_prompt(local))
            if check is None:
                check_web(lambda line: exchange(local.fileno(), line), "127.0.0.1", port)
            else:
                check(local, "127.0.0.1", port)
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
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--port", help="XIAO USB serial port (leaves web running)")
    mode.add_argument("--qemu", nargs=argparse.REMAINDER)
    args = parser.parse_args()
    if args.port:
        with serial(args.port) as send:
            check_web(send, BOARD, 80)
        print(f"SwiftBSD-M USB Ethernet HTTP passed. Open http://{BOARD}/")
    else:
        qemu(args.qemu)
        print("SwiftBSD-M QEMU Ethernet HTTP passed")
