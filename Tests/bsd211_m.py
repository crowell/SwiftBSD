"""2.11BSD on SwiftBSD-M. The real-board test never formats flash or enables audio."""
import argparse
import http.client
import json
import secrets
import time

from user_m import exchange, guest_prompt, match, read_prompt, upload
from xiao_upload import PROMPT, serial_console
from web_m import BOARD, DASHBOARD, qemu


def check_programs(command):
    images = b"echo cat grep ls sh sed expr test pwd ed rm cp kill wc".split()
    match(rb"2\.11BSD PDP-11: " + b" ".join(images), command(b"bsd list"))
    match(b"hello, Sense", command(b"bsd echo hello, Sense"))
    names = command(b"bsd ls /bin").split()
    if not set(images).issubset(names):
        raise RuntimeError(f"missing /bin entries in {names!r}")
    match(rb"\s*3", command(b"bsd -c echo this is something | grep this | wc -w"))
    stats = command(b"bsd stats")
    match(rb"exit 0 exec 4 fork 3 cow [1-9]\d* traps \d+ peak pages \d+/144", stats)
    print("2.11BSD sh + echo | grep | wc passed,", stats.decode(), flush=True)
    match(rb"\s*18948", command(b"bsd -c cat /bin/sh | wc -c"))
    match(b"42", command(b"bsd -c expr 84 / 2"))
    match(b"ok", command(b"bsd -c test 1 = 1 && echo good | sed s/good/ok/"))
    match(b"one\r\ntwo", command(b"bsd -c for x in one two; do echo $x; done"))
    match(b"/tmp", command(b"bsd -c cd /tmp && pwd"))
    match(b"child", command(b"bsd -c echo child & wait"))
    match(b"caught\r\ndone", command(b"bsd -c trap 'echo caught' 15; kill -15 $$; echo done"))
    match(b"bsd: exit 37", command(b"bsd -c exit 37"))
    match(rb"[0-9]+", command(b"bsd cat /proc/uptime"))
    # Choose unique names for RAM-only files. No permanent storage is modified.
    f = b"/tmp/g" + secrets.token_hex(4).encode()
    match(b"", command(b"bsd -c echo hello > " + f))
    try:
        match(b"hello", command(b"cat " + f))
        match(b"", command(b"bsd cp " + f + b" " + f + b"b"))
        match(b"6\r\nhello", command(b"bsd -c echo 1p | ed " + f + b"b"))
    finally:
        command(b"bsd rm " + f + b" " + f + b"b")
    print("Guest signals, wait, VFS redirection, cp and ed passed", flush=True)


def dashboard(host, port, expect_imu):
    deadline = time.monotonic() + (30 if host == BOARD else 8)
    for path in ("/api/status", "/"):
        while True:
            conn = http.client.HTTPConnection(host, port, timeout=5)
            try:
                conn.request("GET", path)
                response = conn.getresponse()
                data = response.read(32769)
                if response.status != 200:
                    raise RuntimeError(f"HTTP {path} failed with {response.status}")
                break
            except (OSError, http.client.HTTPException):
                if time.monotonic() >= deadline:
                    raise
                time.sleep(0.3)
            finally:
                conn.close()
        if path == "/":
            if data != DASHBOARD.read_bytes():
                raise RuntimeError("dashboard does not match this build")
        else:
            state = json.loads(data)
            if expect_imu:
                if (not isinstance(state["imu"], list) or len(state["imu"]) != 6
                        or not all(isinstance(n, int) for n in state["imu"])):
                    raise RuntimeError(f"expected six IMU values, got {state['imu']!r}")
            elif state["imu"] is not None:
                raise RuntimeError("expected the IMU to be off")
            if state["audio"] is not None:
                raise RuntimeError("expected microphone off")


def interactive(fd, host, port, expect_imu):
    match(b"bsd\r\n", guest_prompt(fd, b"bsd\r"))
    match(b"x=working\r\n", guest_prompt(fd, b"x=working\r"))
    dashboard(host, port, expect_imu)
    match(rb"echo \$x \| cat\r\nworking\r\n", guest_prompt(fd, b"echo $x | cat\r"))
    # Historical interactive sh returns to its prompt on 'exit' via sigreturn.
    match(b"exit\r\n", guest_prompt(fd, b"exit\r"))
    guest_prompt(fd, b"\x04", PROMPT)
    print("Interactive 2.11BSD sh, concurrent Swift dashboard and Ctrl-D passed")


def simulation(link, host, port):
    def command(line, expected=None):
        reply = exchange(link.fileno(), line)
        if expected is not None and reply != expected:
            raise RuntimeError(f"{line!r} returned {reply!r}, expected {expected!r}")
        return reply

    check_programs(command)
    command(b"imu on", b"imu: unavailable in QEMU")
    command(b"mic on", b"mic: unavailable in QEMU")
    command(b"web start")
    interactive(link.fileno(), host, port, False)
    link.sendall(b"bsd -c while :; do :; done\rpending\r\x03")
    match(rb"(?s).*\^C\r\nbsd: exit 130", read_prompt(link))
    command(b"bsd echo recovered", b"recovered")
    print("Ctrl-C while guest stdin is queued passed")
    command(b"web stop")
    # This destructive setup is reachable only on a freshly spawned simulator.
    command(b"fs format CONFIRM", b"fs: formatted")
    upload(command, "/flash/rc", b"echo booted | grep boot\n")
    upload(command, "/flash/swiftbsd.rc", b"echo skipped > /tmp/unmarked\n")
    command(b"reboot")
    command(b"ls /tmp", b"(empty)")
    command(b"bsd sh /flash/rc", b"booted")
    upload(command, "/flash/swiftbsd.rc", b": SwiftBSD-M startup\nsh /flash/rc > /tmp/boot\n")
    command(b"reboot")
    command(b"cat /tmp/boot", b"booted")
    print("2.11BSD script from emulated flash after reboot passed")


def board(port, sense):
    with serial_console(port) as (command, fd):
        command(b"mic status", b"mic: off")
        print("Last guest session:", command(b"bsd stats").decode(), flush=True)

        def timed(line):
            long_pipe = line == b"bsd -c cat /bin/sh | wc -c"
            if long_pipe:
                print("Timing the 18,948-byte pipeline on the Cortex-M4...", flush=True)
            start = time.monotonic()
            reply = command(line, timeout=60 if long_pipe else 15)
            if long_pipe:
                print(f"wc -c returned {reply.strip().decode()} in {time.monotonic()-start:.2f} s", flush=True)
            return reply

        check_programs(timed)
        command(b"web start")
        if sense:
            result = command(b"imu on")
            if result != b"imu: on":
                raise RuntimeError(f"IMU startup failed: {result!r}")
            print(command(b"imu info").decode(), flush=True)
            for line in (b"imu read", b"bsd cat /dev/imu0"):
                values = match(rb"-?\d+(?: -?\d+){5}", command(line))[0]
                print(line.decode(), "->", values.decode(), flush=True)
            match(rb"-?\d+(?: -?\d+){2}", command(b"bsd cat /dev/gyro0"))
        interactive(fd, BOARD, 80, command(b"imu status") == b"imu: on")
        command(b"mic status", b"mic: off")
    print(f"SwiftBSD-M USB 2.11BSD passed. Open http://{BOARD}/")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--port", help="XIAO USB serial port (leaves web running)")
    parser.add_argument("--sense", action="store_true", help="also start and verify the physical Sense IMU")
    mode.add_argument("--qemu", nargs=argparse.REMAINDER)
    args = parser.parse_args()
    if args.port:
        board(args.port, args.sense)
    elif args.sense:
        parser.error("--sense requires --port")
    else:
        qemu(args.qemu, simulation)
