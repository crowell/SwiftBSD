"""Cross-link a pthread probe and run it on a disposable FreeBSD guest image."""
import hashlib
import os
from pathlib import Path
import runpy
import select
import subprocess
import sys
import tarfile
import tempfile
import time


def build(clang, archive, image):
    base = runpy.run_path("Tools/pack-base.py")
    if image.suffix != ".img" or image.resolve() == archive.resolve():
        raise SystemExit("Expected a separate test image")
    site = base["site_files"](Path("Config"), archive, image)
    with archive.open("rb") as source, tempfile.TemporaryDirectory(dir=image.parent) as work:
        digest = hashlib.sha256()
        for chunk in iter(lambda: source.read(1 << 20), b""):
            digest.update(chunk)
        machine = base["ARCHIVES"].get(digest.hexdigest())
        if machine not in (62, 183):
            raise SystemExit("Expected a pinned FreeBSD base.txz")
        cpu = "aarch64" if machine == 183 else "x86_64"
        root = Path(work).resolve()
        # Extract only from the authenticated archive, never the host SDK.
        source.seek(0)
        subprocess.run(["tar", "-xJf", "-", "-C", root, "./usr/include", "./usr/lib",
                        "./lib", "./libexec"], stdin=source, check=True)
        program = root / "pthread-probe"
        subprocess.run([clang, f"--target={cpu}-unknown-freebsd15.2", f"--sysroot={root}",
                        "-fuse-ld=lld", "-pthread", "-fPIE", "-pie", "-Wall", "-Werror",
                        "Tests/threads.c", "-o", program], check=True)
        source.seek(0)
        with (root / "test.img").open("wb") as output:
            output.write(bytes(base["HEADER"].size))
            nodes = base["payloads"](source, output)
            base["add_site"](nodes, output, site)
            member = tarfile.TarInfo("./usr/bin/pthread-probe")
            member.mode = 0o755
            path = base["absolute"](member.name)
            if path in nodes:
                raise SystemExit("Test binary would replace a release file")
            data = program.read_bytes()
            output.write(bytes(-output.tell() % 4096))
            nodes[path] = base["Node"](member, output.tell(), len(data))
            output.write(data)
            base["finish"](machine, nodes, output)
        (root / "test.img").replace(image)


def run(argv):
    output = bytearray()
    sent = login = False
    deadline = time.monotonic() + 180
    with subprocess.Popen(argv, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          stderr=subprocess.STDOUT) as guest:
        try:
            while time.monotonic() < deadline:
                if not select.select([guest.stdout], [], [], 1)[0]:
                    continue
                block = os.read(guest.stdout.fileno(), 4096)
                if not block:
                    break
                sys.stdout.buffer.write(block)
                sys.stdout.buffer.flush()
                output.extend(block)
                if len(output) > 1 << 20 or b"FAIL " in output:
                    raise SystemExit("Guest reported failure or exceeded output limit")
                if not login and b"login: " in output:
                    guest.stdin.write(b"root\r")
                    guest.stdin.flush()
                    login = True
                if not sent and (b"RETURN for /bin/sh:" in output or
                                 (login and b"root@swiftbsd:~ # " in output)):
                    guest.stdin.write(b'\n/usr/bin/pthread-probe\necho pthread-status=$?\n/sbin/reboot -pq\n')
                    guest.stdin.flush()
                    sent = True
            else:
                raise SystemExit("Timed out running pthread probe")
            code = guest.wait(timeout=2)
        finally:
            if guest.poll() is None:
                guest.kill()
    lines = output.splitlines()
    if code or not sent or any(line not in lines for line in
                               (b"pthread probe passed", b"pthread-status=0", b"System halted")):
        raise SystemExit("pthread probe failed")


if __name__ == "__main__":
    if len(sys.argv) == 5 and sys.argv[1] == "build":
        build(sys.argv[2], Path(sys.argv[3]), Path(sys.argv[4]))
    elif len(sys.argv) >= 3 and sys.argv[1] == "run":
        run(sys.argv[2:])
    else:
        raise SystemExit("usage: threads.py build CLANG BASE.txz TEST.img | run QEMU [flags...]")
