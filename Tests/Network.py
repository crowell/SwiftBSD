"""Boot a full, unconfigured FreeBSD base and exercise its stock network clients.

The two host ports bind to loopback only. QEMU slirp exposes them at 10.0.2.2.
The guest's own nc answers a single DNS query at 127.0.0.1 on the guest.
"""
import os
import select
import socket
import subprocess
import sys
import time


def commands(udp, tcp):
    # With no resolv.conf, FreeBSD's libc queries the guest's loopback server.
    # Preserve the randomized ID, answer swiftbsd.test. IN A with 10.0.2.2,
    # and write the entire reply in one datagram. Never use an external DNS
    # server if someone runs this against a locally configured image.
    return rf"""
/sbin/kldload mac_ifoff && /sbin/kldstat -m mac_ifoff && echo ifoff_loaded
echo SERVER_REPLY | /usr/bin/nc -4 -n -N -l -w 5 127.0.0.1 19001 >/tmp/server &
server=$!
/bin/sleep 1
echo CLIENT_REQUEST | /usr/bin/nc -4 -n -N -w 5 127.0.0.1 19001
echo connect_status=$?
wait $server
echo accept_status=$?
/bin/cat /tmp/server
/rescue/ping -4 -n -t 1 -c 1 10.0.2.2 2>/tmp/blocked || /bin/cat /tmp/blocked
/sbin/sysctl security.mac.ifoff.other_enabled=1 && echo ifoff_allowed
/rescue/ping -4 -n -c 1 10.0.2.2
echo ping_status=$?
/sbin/kldunload mac_ifoff && echo ifoff_unloaded
echo UDP_REQUEST | /usr/bin/nc -4 -u -n -w 2 10.0.2.2 {udp}
echo udp_status=$?
if [ ! -e /etc/resolv.conf ]; then
  {{
    while [ ! -s /tmp/query ]; do /bin/sleep 0.1; done
    {{
      /rescue/dd if=/tmp/query bs=2 count=1 2>/dev/null
      printf '\201\200\000\001\000\001\000\000\000\000'
      printf '\010swiftbsd\004test\000\000\001\000\001'
      printf '\300\014\000\001\000\001\000\000\000\001\000\004\012\000\002\002'
    }} >/tmp/reply
    /bin/cat /tmp/reply
  }} | /usr/bin/nc -4 -u -n -l -w 3 127.0.0.1 53 >/tmp/query &
  /bin/sleep 1
  printf '%05000d\n' 0 | /usr/bin/nc -4 -w 5 swiftbsd.test. {tcp}
  echo tcp_status=$?
  test -s /tmp/query && echo dns_status=$?
fi
/usr/bin/fetch -q -T 10 -o /tmp/file http://10.0.2.2:{tcp}/example
echo fetch_status=$?
/usr/bin/cksum </tmp/file
/usr/bin/fetch -q -T 30 -o - http://10.0.2.2:{tcp}/stream | /usr/bin/cksum
echo stream_status=$?
/sbin/reboot -pq
""".encode("ascii")


def serve_tcp(listener, request):
    with listener.accept()[0] as client:
        client.settimeout(30)
        with client.makefile("rb") as stream:
            if request == 0:
                expected = b"0" * 5000 + b"\n"  # spans several MSS-sized writes
                if stream.read(len(expected)) != expected:
                    sys.exit("Incorrect TCP stream received by the host")
                client.sendall(b"TCP_REPLY\n")
                return
            path = b"/stream" if request == 2 else b"/example"
            if stream.readline(256) != b"GET " + path + b" HTTP/1.1\r\n":
                sys.exit("Incorrect HTTP request line")
            for _ in range(32):
                if stream.readline(4096) == b"\r\n":
                    break
            else:
                sys.exit("Invalid HTTP headers")
            # The small transfer goes to tmpfs. Stream 4 MiB directly to
            # cksum to exercise many window updates without a file-size cap.
            body = bytes(range(256)) * (16384 if request == 2 else 128)
            client.sendall(f"HTTP/1.1 200 OK\r\nContent-Length: {len(body)}\r\n"
                           "Connection: close\r\n\r\n".encode("ascii") + body)


def test(udp, tcp):
    for endpoint in (udp, tcp):
        endpoint.bind(("127.0.0.1", 0))
    tcp.listen(1)
    request = 0
    started = None
    script = commands(udp.getsockname()[1], tcp.getsockname()[1])
    output = bytearray()
    with subprocess.Popen(sys.argv[1:], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          stderr=subprocess.STDOUT) as guest:
        deadline = time.monotonic() + 120
        inputs = [guest.stdout, tcp, udp]
        try:
            while time.monotonic() < deadline:
                ready = select.select(inputs, [], [], 1)[0]
                if udp in ready:
                    data, source = udp.recvfrom(2048)
                    if data != b"UDP_REQUEST\n":
                        sys.exit("Incorrect UDP datagram received by the host")
                    udp.sendto(b"UDP_REPLY\n", source)
                    inputs.remove(udp)
                if tcp in ready:
                    if request == 2:
                        started = time.monotonic()
                        inputs.remove(tcp)
                    serve_tcp(tcp, request)
                    request += 1
                if guest.stdout not in ready:
                    continue
                chunk = os.read(guest.stdout.fileno(), 4096)
                if not chunk:
                    break
                sys.stdout.buffer.write(chunk)
                sys.stdout.buffer.flush()
                output.extend(chunk)
                if started is not None and b"2852454 4194304" in output:
                    elapsed = time.monotonic() - started
                    print(f"HTTP to guest cksum: {4 / elapsed:.2f} MiB/s", flush=True)
                    started = None
                if len(output) > 1024 * 1024 or b"FAIL " in output:
                    sys.exit("Guest fault or excessive output")
                if script and b"RETURN for /bin/sh:" in output:
                    guest.stdin.write(script)
                    guest.stdin.flush()
                    script = None
            else:
                sys.exit("Network guest timed out")
            if guest.wait(timeout=2) or len(inputs) != 1:
                sys.exit("Guest exited before completing all exchanges")
        finally:
            if guest.poll() is None:
                guest.kill()
    lines = output.splitlines()
    for line in (b"ping: sendto: Operation not permitted",
                 b"ifoff_loaded", b"ifoff_allowed", b"ifoff_unloaded", b"IPv4 online", b"SERVER_REPLY", b"connect_status=0", b"CLIENT_REQUEST",
                 b"accept_status=0", b"ping_status=0", b"UDP_REPLY", b"udp_status=0",
                 b"TCP_REPLY", b"tcp_status=0", b"dns_status=0", b"fetch_status=0",
                 b"3080895703 32768", b"2852454 4194304", b"stream_status=0", b"System halted"):
        if line not in lines:
            sys.exit(f"Missing guest output {line!r}")
    if b"64 bytes from 10.0.2.2: icmp_seq=0" not in output:
        sys.exit("No ICMP reply from slirp")


if __name__ == "__main__":
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as udp, \
            socket.socket(socket.AF_INET, socket.SOCK_STREAM) as tcp:
        test(udp, tcp)
