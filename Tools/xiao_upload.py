"""Install a file on SwiftBSD-M over USB serial without running it."""
import argparse
from contextlib import contextmanager
import os
from pathlib import Path
import re
import select
import termios
import time
import tty
import zlib

LIMIT = 24 * 1024
CHUNK = 39  # "upload data 24575 " + 78 hex digits fills the 96-byte line.
PROMPT = b"swiftbsd-m# "


def validate(path, image):
    match = re.fullmatch(r"/(bin|flash)/([A-Za-z0-9._-]+)", path)
    if (not match or match[2] in (".", "..") or len(path) > 63 or
            (match[1] == "flash" and len(match[2]) > 23)):
        raise ValueError("expected /bin/NAME or /flash/NAME with a valid filename")
    if not 1 <= len(image) <= LIMIT:
        raise ValueError(f"file must contain 1..{LIMIT} bytes")


def upload(command, path, image):
    """Use a command(line, expected_reply) callback for either QEMU or USB."""
    validate(path, image)
    crc = zlib.crc32(image)
    command(f"upload begin {path} {len(image)} {crc:08x}".encode(), b"upload: ready")
    for pos in range(0, len(image), CHUNK):
        block = image[pos:pos + CHUNK]
        command(f"upload data {pos} {block.hex()}".encode(),
                f"upload: {pos + len(block)}".encode())
    command(b"upload end", b"upload: installed")


def exchange(fd, line, timeout=5.0):
    """Match the complete echoed command, reply and next prompt."""
    if not 1 <= len(line) <= 96 or any(c < 32 or c > 126 for c in line):
        raise ValueError("expected a single printable shell line up to 96 bytes")
    pending = line + b"\r"
    echo = line + b"\r\n"
    received = bytearray()
    deadline = time.monotonic() + timeout
    while len(received) < 4096:
        left = deadline - time.monotonic()
        if left <= 0:
            break
        try:
            if pending:
                if not select.select([], [fd], [], left)[1]:
                    break
                count = os.write(fd, pending)
                if not count:
                    break
                pending = pending[count:]
                continue
            if not select.select([fd], [], [], left)[0]:
                break
            chunk = os.read(fd, 1024)
        except BlockingIOError:
            continue
        except OSError as error:
            raise RuntimeError(f"USB error after {line!r}: {error}, tail {bytes(received[-192:])!r}") from error
        if not chunk:
            break
        received.extend(chunk)
        start = received.find(echo)
        if start >= 0 and received.endswith(PROMPT):
            body = bytes(received[start + len(echo):-len(PROMPT)])
            return body[:-2] if body.endswith(b"\r\n") else body
    raise RuntimeError(f"no complete reply to {line!r}, tail {bytes(received[-192:])!r}")


@contextmanager
def serial_console(path):
    """Open an explicit POSIX serial port and restore the terminal on exit."""
    fd = os.open(path, os.O_RDWR | os.O_NOCTTY | os.O_NONBLOCK)
    saved = None
    try:
        saved = termios.tcgetattr(fd)
        tty.setraw(fd, termios.TCSANOW)
        settings = termios.tcgetattr(fd)
        settings[4] = settings[5] = termios.B115200
        termios.tcsetattr(fd, termios.TCSANOW, settings)

        def command(line, reply=None, *, timeout=5.0):
            result = exchange(fd, line, timeout)
            if reply is not None and result != reply:
                if result == b"upload: install error 19":
                    raise RuntimeError("external flash volume unavailable, check fs status or use /bin")
                if result == b"upload: install error 28":
                    raise RuntimeError("insufficient space or directory slots on destination")
                raise RuntimeError(f"{line!r} returned {result[:192]!r}, expected {reply!r}")
            return result

        # Cancel any unfinished line on connect.
        os.write(fd, b"\x15")
        time.sleep(0.1)
        command(b"uname -a", b"SwiftBSD-M armv7em Cortex-M4 XIAO nRF52840")
        yield command, fd
    finally:
        try:
            if saved is not None:
                termios.tcsetattr(fd, termios.TCSANOW, saved)
        finally:
            os.close(fd)


@contextmanager
def serial(path):
    with serial_console(path) as (command, _):
        yield command


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("port", help="USB serial port, e.g. /dev/cu.usbmodem101")
    parser.add_argument("source", type=Path, help="local ELF or binary file")
    parser.add_argument("destination", help="/bin/NAME in RAM or /flash/NAME on a formatted volume")
    args = parser.parse_args()
    try:
        with args.source.open("rb") as stream:
            image = stream.read(LIMIT + 1)
        validate(args.destination, image)
        with serial(args.port) as send:
            upload(send, args.destination, image)
        print(f"Installed {len(image)} bytes at {args.destination}")
    except (OSError, RuntimeError, ValueError, termios.error) as error:
        parser.error(str(error))
