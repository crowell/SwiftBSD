"""Exercise QEMU's host UI resize callback without changing the guest mode from a shell."""
import socket
import struct
import time

from session import visible, windows


def handshake(sock):
    def read(count):
        data = sock.recv(count, socket.MSG_WAITALL)
        if len(data) != count:
            raise RuntimeError("truncated QEMU RFB response")
        return data

    if read(12) != b"RFB 003.008\n":
        raise RuntimeError("expected QEMU RFB 3.8")
    sock.sendall(b"RFB 003.008\n")
    if 1 not in read(read(1)[0]):
        raise RuntimeError("unexpected security type on private test socket")
    sock.sendall(b"\x01")
    if read(4) != bytes(4):
        raise RuntimeError("private display handshake failed")
    sock.sendall(b"\x01")  # shared
    init = read(24)
    length = int.from_bytes(init[20:24], "big")
    if length > 4096:
        raise RuntimeError("invalid display name length")
    read(length)
    sock.sendall(struct.pack(">BxHi", 2, 1, -308))  # ExtendedDesktopSize


def exercise(c, directory, path):
    with socket.socket(socket.AF_UNIX) as sock:
        sock.settimeout(5)
        sock.connect(str(path))
        handshake(sock)
        for width, height in ((1280, 960), (1152, 700), (1283, 773), (1920, 1080),
                              (800, 600), (1024, 768)):
            start = time.monotonic()
            # RFB SetDesktopSize with one monitor. QEMU sends the same GPU
            # config change as a Cocoa windowDidResize notification.
            sock.sendall(struct.pack(">BxHHBxIHHHHI", 251, width, height, 1,
                                     0, 0, 0, width, height, 0))
            while time.monotonic() - start < 12:
                c.until(None, timeout=0.15)
                w, h, pixels = c.session.frame()
                if (w, h) == (width, height) and len(set(pixels[:w * 3 * 24])) > 24:
                    break
            else:
                c.run("sysctl hw.bus.devctl_queue; xrandr; ps -ax", diagnostic=True)
                raise RuntimeError(f"resize to {width}x{height} did not paint, last frame {w}x{h}")
            elapsed = time.monotonic() - start
            c.run("xrandr --current", f"current {width} x {height},".encode(), quiet=True)
            windows(c, directory, lambda t: visible(t, width, height), "resize")
            print(f"PASS host resize to {width}x{height}, painted in {elapsed:.2f} s", flush=True)
