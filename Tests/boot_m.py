"""Drive the interrupt-backed Cortex-M4 shell over QEMU's emulated UART."""
import os
import re
import select
import subprocess
import sys
import time

PROMPT = b"swiftbsd-m# "
NAME = b"SwiftBSD-M armv7em Cortex-M4 QEMU MPS2-AN386\r\n"
BANNER = NAME + b"Type help for commands.\r\n"


def test_serial(guest):
    def exchange(command, expected):
        guest.stdin.write(command)
        guest.stdin.flush()
        received = b""
        deadline = time.monotonic() + 5
        while not received.endswith(PROMPT):
            left = deadline - time.monotonic()
            if left <= 0 or not select.select([guest.stdout], [], [], left)[0]:
                raise RuntimeError(f"timeout after {command!r}, received {received!r}")
            chunk = os.read(guest.stdout.fileno(), 4096)
            if not chunk or len(received) > 4096:
                raise RuntimeError(f"lost UART after {command!r}, received {received!r}")
            received += chunk
        response = received[:-len(PROMPT)]
        if isinstance(expected, bytes):
            if response != expected:
                raise RuntimeError(f"{command!r} returned {response!r}, expected {expected!r}")
        elif not expected.fullmatch(response):
            raise RuntimeError(f"{command!r} returned {response!r}, expected {expected.pattern!r}")
        return response

    exchange(b"", BANNER)
    exchange(b"help\r\n", b"help\r\nhelp  uname [-a]  echo [text]  uptime  led [on|off|blink]  reboot\r\n"
             b"ps  jobs  kill PID  spin &  count MS &  blink MS &  sleep MS [&]\r\n"
             b"fs status  fs format CONFIRM  ls  df  cat  write  append  rm\r\n"
             b"gpio mode|read|write  adc  i2c read|write|reg  spi xfer\r\n"
             b"ble [on|off|status|recv|send TEXT]\r\n"
             b"imu on|off|status|read  mic on|off|status|read\r\n" +
             (b"sh  rescue --list  rescue CMD  /rescue/CMD  native stats  pipes | < > >>\r\n" if os.getenv("M_NATIVE") == "1" else b"") +
             (b"bsd [program args]  bsd -c COMMAND  bsd list|stats\r\n" if os.getenv("M_BSD211") == "1" else b"") +
             b"web start|status|stop\r\n"
             b"ls /  cat PATH  write PATH TEXT  run PATH [&]  ./NAME [&]  last  upload\r\n")
    exchange(b"uname -a\n", b"uname -a\r\n" + NAME)
    exchange(b"  echo  hello  world \r", b"  echo  hello  world \r\nhello  world\r\n")
    exchange(b"echo ax\x7fb\x08c\r", b"echo ax\b \bb\b \bc\r\nac\r\n")
    exchange(b"reboot\x03", b"reboot^C\r\n")
    exchange(b"led on\x15", b"led on^U\r\n")
    exchange(b"?x\n", b"?x\r\nunknown command (try help)\r\n")
    # An overlong line must never execute even when the prefix is a valid command.
    limit = b"echo " + b"x" * 91
    exchange(limit + b"\n", limit + b"\r\n" + b"x" * 91 + b"\r\n")
    prefix = b"reboot" + b" " * 90
    exchange(prefix + b"x\n", prefix + b"\r\ninput overflow, line discarded\r\n")
    exchange(b"\r", b"\r\n")
    exchange(b"led off\n", b"led off\r\noff\r\n")
    exchange(b"led\n", b"led\r\noff\r\n")
    exchange(b"led on\n", b"led on\r\non\r\n")
    exchange(b"led blink\r", b"led blink\r\nblink on\r\n")
    uptime = re.compile(rb"uptime\r\n(\d+) ms\r\n")
    first = int(uptime.fullmatch(exchange(b"uptime\n", uptime))[1])
    deadline = time.monotonic() + 4
    while True:
        time.sleep(0.05)
        if exchange(b"led\r", re.compile(rb"led\r\nblink (on|off)\r\n")).endswith(b"off\r\n"):
            break
        if time.monotonic() > deadline:
            raise RuntimeError("heartbeat task did not run while the console was idle")
    last = int(uptime.fullmatch(exchange(b"uptime\r", uptime))[1])
    if last <= first:
        raise RuntimeError("SysTick did not advance")

    def command(line, reply):
        exchange(line + b"\r", line + b"\r\n" + (reply + b"\r\n" if reply else b""))

    header = b"PID NAME STATE RUNS WORK"
    command(b"jobs", header)
    for pid in (b"0", b"1", b"2"):
        command(b"kill " + pid, b"protected task")
    command(b"kill 4294967296", b"usage: kill PID")
    command(b"spin &", b"[3] spin")
    command(b"spin &", b"[4] spin")
    command(b"count 5 &", b"[5] count")
    command(b"blink 10 &", b"[6] blink")
    command(b"blink 10 &", b"blue LED busy")
    command(b"sleep 60000 &", b"[7] sleep")
    command(b"spin &", b"job table full")

    def counters():
        rows = exchange(b"ps\r", re.compile(rb"ps\r\n" + header + rb"\r\n(.+\r\n){8}"))
        tasks = [row.split() for row in rows.splitlines()[2:]]
        names = [b"idle", b"shell", b"heartbeat", b"spin", b"spin", b"count", b"blink", b"sleep"]
        if [task[1] for task in tasks] != names or tasks[-1][2] != b"sleep":
            raise RuntimeError(f"unexpected tasks {tasks!r}")
        return [int(task[4]) for task in tasks[3:7]]

    command(b"sleep 50", b"")
    before = counters()
    command(b"sleep 100", b"")
    after = counters()
    if any(y <= x for x, y in zip(before, after)):
        raise RuntimeError(f"starved job under load {before} -> {after}")
    for pid in (b"3", b"4", b"5", b"6", b"7"):
        command(b"kill " + pid, b"killed")
    command(b"kill 3", b"no such job")
    command(b"sleep 10 &", b"[8] sleep")
    command(b"sleep 50", b"")
    command(b"jobs", header)
    command(b"gpio mode D2 out", b"ok")
    command(b"gpio write D2 1", b"ok")
    command(b"gpio read D2", b"1")
    command(b"gpio read D6", b"pin unavailable")
    for name in (b"imu", b"mic"):
        command(name + b" status", name + b": off")
        command(name + b" on", name + b": unavailable in QEMU")
        command(name + b" read", name + b": off")
    command(b"adc D0", b"unavailable in QEMU")
    command(b"ble on", b"ble: unavailable in QEMU")
    unknown = b"fs: unformatted or corrupt (fs format CONFIRM)"
    command(b"fs status", unknown)
    command(b"write note hi", unknown)
    command(b"fs format", b"usage: fs status | fs format CONFIRM (discards external flash contents)")
    command(b"fs format CONFIRM", b"fs: formatted")
    command(b"write note hello", b"note: 5 bytes")
    command(b"append note !", b"note: 6 bytes")
    command(b"ls", b"note 6")
    command(b"df", b"6 bytes, 509/510 sectors free, 1/64 files")
    command(b"spin &", b"[9] spin")
    exchange(b"reboot\r", b"reboot\r\nrebooting\r\n" + BANNER)
    command(b"jobs", header)
    command(b"fs status", b"fs: mounted")
    command(b"cat note", b"hello!")
    command(b"rm note", b"removed")
    command(b"cat note", b"fs: not found")
    exchange(b"echo ready\r", b"echo ready\r\nready\r\n")


if __name__ == "__main__":
    with subprocess.Popen(sys.argv[1:], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          stderr=subprocess.STDOUT) as qemu:
        try:
            test_serial(qemu)
        finally:
            qemu.terminate()
            try:
                qemu.wait(timeout=2)
            except subprocess.TimeoutExpired:
                qemu.kill()
    print("SwiftBSD-M passed Cortex-M4 boot, UART input, line editing, overflow, timer, LED, preemption, GPIO, filesystem and reboot")
