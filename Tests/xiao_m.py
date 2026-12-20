"""Check a flashed board on an explicitly selected POSIX USB serial port."""
import os
import re
import select
import sys
import termios
import time
import tty


def check_port(path):
    fd = os.open(path, os.O_RDWR | os.O_NOCTTY | os.O_NONBLOCK)
    saved = termios.tcgetattr(fd)
    try:
        tty.setraw(fd, termios.TCSANOW)
        settings = termios.tcgetattr(fd)
        settings[4] = settings[5] = termios.B115200
        termios.tcsetattr(fd, termios.TCSANOW, settings)

        def run(command, result):
            os.write(fd, command + b"\r")
            data = bytearray()
            deadline = time.monotonic() + 4
            while len(data) < 4096:
                left = deadline - time.monotonic()
                if left <= 0 or not select.select([fd], [], [], left)[0]:
                    break
                chunk = os.read(fd, 4096)
                if not chunk:
                    break
                sys.stdout.buffer.write(chunk)
                sys.stdout.buffer.flush()
                data.extend(chunk)
                match = re.search(re.escape(command) + rb"\r\n" + result + rb"\r\nswiftbsd-m# ", data)
                if match:
                    return match
            raise RuntimeError(f"no expected response to {command!r} on {path}")

        # The initial prompt can arrive before or after the port switches to raw mode.
        os.write(fd, b"\x15")
        time.sleep(0.1)
        run(b"uname -a", rb"SwiftBSD-M armv7em Cortex-M4 XIAO nRF52840")
        run(b"echo serial-ok", rb"serial-ok")
        first = int(run(b"uptime", rb"(\d+) ms")[1])
        time.sleep(0.1)
        last = int(run(b"uptime", rb"(\d+) ms")[1])
        if first == last:
            raise RuntimeError("clock did not advance")

        run(b"ps", rb"PID NAME STATE RUNS WORK\r\n0 idle ready \d+ \d+\r\n"
            rb"1 shell running \d+ \d+\r\n2 heartbeat (?:sleep|ready) \d+ \d+(?:\r\n[^\r]+)*")
        pid = run(b"spin &", rb"\[(\d+)\] spin")[1]
        try:
            def work():
                rows = run(b"jobs", rb"PID NAME STATE RUNS WORK((?:\r\n[^\r]+)+)")[1]
                match = re.search(rb"\r\n" + pid + rb" spin ready \d+ (\d+)", rows)
                if not match:
                    raise RuntimeError("spin task missing")
                return int(match[1])

            start = work()
            time.sleep(0.1)
            if work() == start:
                raise RuntimeError("spin task made no progress")
        finally:
            run(b"kill " + pid, rb"killed")

        # Only read the storage, pins and BLE state. No radio or output drivers.
        run(b"ble status", rb"ble: (off|advertising|connected|subscribed), queued \d+, dropped \d+")
        run(b"gpio read D2", rb"[01]")
        run(b"adc D0", rb"\d+")
        run(b"fs id", rb"flash: JEDEC 856015")
        run(b"fs status", rb"fs: (mounted|unformatted or corrupt \(fs format CONFIRM\))")
        print("\nSwiftBSD-M USB serial shell, preemption, GPIO, ADC and flash probe passed")
    finally:
        try:
            termios.tcsetattr(fd, termios.TCSANOW, saved)
        finally:
            os.close(fd)


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit("usage: python3 Tests/xiao_m.py /dev/cu.usbmodem...")
    check_port(sys.argv[1])
