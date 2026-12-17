"""Check UEFI login, cooperative sleep and the x86 halt path under QEMU."""
import os
import re
import select
import socket
import subprocess
import sys
import time


def exercise(guest):
    deadline = time.monotonic() + 750
    output = bytearray()

    def expect(marker):
        while marker not in output:
            if time.monotonic() >= deadline:
                sys.exit(f"Timed out waiting for {marker!r}")
            if not select.select([guest.stdout], [], [], 1)[0]:
                continue
            block = os.read(guest.stdout.fileno(), 4096)
            if not block:
                sys.exit("QEMU exited before the CPU halt check")
            sys.stdout.buffer.write(block)
            sys.stdout.buffer.flush()
            output.extend(block.replace(b"\r", b""))
            if len(output) > 1024 * 1024:
                sys.exit("Guest exceeded the serial output budget")
            for error in (b"FAIL ", b"Login incorrect", b"getty repeating",
                          b"Timer preemption online", b"sleep: "):
                if error in output:
                    sys.exit(f"Unexpected cooperative boot output {error!r}")

    def send(command):
        guest.stdin.write(command)
        guest.stdin.flush()

    expect(b"FreeBSD base mounted read-only\n")
    expect(b"FreeBSD user /sbin/init via ld-elf.so.1 entry=")
    expect(b"login: ")
    send(b"root\r")  # Fresh, isolated release image
    expect(b"root@swiftbsd:~ # ")
    send(b"/usr/bin/id\n")
    expect(b"\nuid=0(root) gid=0(wheel) groups=0(wheel),5(operator)\n")

    # The deadline spans multiple bounded polling intervals. Catch an
    # early success even if the shell reports an exit status of zero.
    start = time.monotonic()
    send(b"/bin/sleep 1.5; echo slept=$?\n")
    expect(b"\nslept=0\n")
    if time.monotonic() - start < 1.35:
        sys.exit("Cooperative sleep returned early")
    send(b"/sbin/reboot -pq\n")
    expect(b"\nSystem halted\n")


def check_halt(monitor):
    # The serial shutdown message precedes CLI/HLT. Verify the CPU state
    # through an inherited local socket before asking QEMU itself to quit.
    deadline = time.monotonic() + 5

    def response():
        reply = bytearray()
        while not reply.endswith(b"(qemu) "):
            if time.monotonic() >= deadline or len(reply) > 65536:
                sys.exit("Missing QEMU monitor prompt")
            block = monitor.recv(4096)
            if not block:
                sys.exit("QEMU monitor closed unexpectedly")
            reply.extend(block)
        return reply

    monitor.settimeout(2)
    response()  # greeting
    while time.monotonic() < deadline:
        monitor.sendall(b"info registers\n")
        match = re.search(rb"\bRFL=([0-9a-fA-F]+)\b.*\bCPL=0\b.*\bHLT=1\b", response())
        if match and int(match[1], 16) & 0x200 == 0:
            return
        time.sleep(0.05)
    sys.exit("Expected ring 0 HLT with interrupts masked")


def run(argv):
    index = argv.index("-monitor") if "-monitor" in argv else len(argv)
    if argv[index:index + 2] != ["-monitor", "none"]:
        sys.exit("Expected the UEFI QEMU command with -monitor none")
    host, child = socket.socketpair()
    with host, child:
        argv[index:index + 2] = ["-chardev", f"socket,id=state,fd={child.fileno()}",
                                 "-monitor", "chardev:state"]
        with subprocess.Popen(argv, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                              stderr=subprocess.STDOUT, pass_fds=(child.fileno(),)) as guest:
            child.close()
            try:
                exercise(guest)
                check_halt(host)
                host.sendall(b"quit\n")
                if guest.wait(timeout=5):
                    sys.exit("QEMU failed on exit")
            finally:
                if guest.poll() is None:
                    guest.kill()
    print("PASS cooperative x86_64 login, sleep and ring 0 halt")


if __name__ == "__main__":
    try:
        run(sys.argv[1:])
    except (OSError, subprocess.TimeoutExpired) as error:
        sys.exit(str(error))
