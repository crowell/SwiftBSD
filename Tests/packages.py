"""Boot two independent QEMU processes against one fresh package volume."""
import os
from pathlib import Path
import select
import subprocess
import sys
import tempfile
import time


VERIFY = [
    "pkg info -e tree && pkg info -e unzip",
    "pkg check -s -a",
    "/usr/local/bin/tree --version",
    'test "$(/usr/local/bin/unzip -p /packages/sample.zip sample.txt)" = swiftbsd',
    "test -L /usr/local/bin/zipinfo && /usr/local/bin/zipinfo -1 /packages/sample.zip",
]
REMOVE = [
    "pkg delete -y tree unzip",
    "test ! -e /usr/local/bin/tree && test ! -e /usr/local/bin/unzip",
    'test -z "$(pkg info -q)"',
]
INSTALL = [
    # Exercise the guest file like a ports login-shell registration hook.
    "test -f /etc/shells && test ! -L /etc/shells && grep -x /bin/sh /etc/shells",
    "cp /etc/shells /data/original",
    "echo /usr/local/bin/testshell >> /etc/shells",
    "test ! -w /etc && test ! -w /etc/passwd",
    "if rm /etc/shells 2>/dev/null; then false; else true; fi",
    "/packages/pkgmap",
    "/packages/pkgmap --quota /data",
    "pkg -v",
    "cp /packages/tree.pkg /packages/unzip.pkg /data/repo/",
    "pkg add /data/repo/tree.pkg /data/repo/unzip.pkg",
    *VERIFY, *REMOVE,
    "pkg update -f",
    "pkg install -y tree unzip",
    *VERIFY,
    "stat -f %m /usr/local/bin/tree > /data/mtime",
    # A metadata-only checkpoint after the package payload is durable.
    "sync && chflags nodump /usr/local/bin/tree && sync",
    'test "$(stat -f %f /usr/local/bin/tree)" = 1',
]
REOPEN = [
    'test "$(grep -xc /usr/local/bin/testshell /etc/shells)" = 1',
    "cat /data/original > /etc/shells && cmp /data/original /etc/shells",
    'test "$(stat -f %m /usr/local/bin/tree)" = "$(cat /data/mtime)"',
    'test "$(stat -f %f /usr/local/bin/tree)" = 1',
    "chroot -u nobody / /bin/chflags dump /usr/local/bin/tree 2>&1 | grep -F '/usr/local/bin/tree: Operation not permitted'",
    'test "$(stat -f %f /usr/local/bin/tree)" = 1',
    'chflags dump /usr/local/bin/tree && test "$(stat -f %f /usr/local/bin/tree)" = 0',
    *VERIFY, *REMOVE,
    # The dependency and jq both use a POST-INSTALL script to rebuild
    # the runtime linker cache. Check it in this boot, before rc can help.
    "pkg install -y jq",
    "pkg info -e oniguruma && pkg check -s -a",
    """test "$(pkg query '%a' jq)" = 0 && test "$(pkg query '%a' oniguruma)" = 1""",
    "ldconfig -r | grep -q /usr/local/lib/libjq.so",
    "ldconfig -r | grep -q /usr/local/lib/libonig.so",
    """test "$(echo '[21,21]' | /usr/local/bin/jq 'add')" = 42""",
    """test "$(echo '["SwiftBSD"]' | /usr/local/bin/jq -r '.[] | select(test("^Swift"))')" = SwiftBSD""",
    "pkg delete -y jq && pkg info -e oniguruma && pkg autoremove -y",
    "test ! -e /usr/local/bin/jq && test ! -e /usr/local/lib/libonig.so",
    'test -z "$(pkg info -q)"',
]


def boot(argv, commands, log):
    output = bytearray()
    start = time.monotonic()
    with log.open("wb") as out, subprocess.Popen(
            argv, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.STDOUT) as guest:
        def until(marker):
            pos = len(output)
            while time.monotonic() - start < 210:
                if not select.select([guest.stdout], [], [], 1)[0]:
                    continue
                chunk = os.read(guest.stdout.fileno(), 8192)
                if not chunk:
                    break
                out.write(chunk)
                out.flush()
                output.extend(chunk)
                if len(output) > 1 << 20 or b"FAIL " in output:
                    raise RuntimeError("guest failure or excessive output")
                if output.find(marker, pos) != -1:
                    return bytes(output[pos:]).replace(b"\r", b"")
            raise RuntimeError(f"missing {marker!r}")

        def send(line):
            guest.stdin.write(line.encode() + b"\n")
            guest.stdin.flush()

        try:
            startup = until(b"login: ")
            elapsed = time.monotonic() - start
            for msg in (b"FreeBSD user /sbin/init", b"Mounted /data on virtio-blk", b"IPv4 online",
                        b"Mounting late filesystems"):
                if msg not in startup:
                    raise RuntimeError(f"missing {msg!r} during startup")
            prompt = b"root@swiftbsd:~ # "
            send("root")
            until(prompt)
            for i, line in enumerate(commands):
                label = f"status{i}="
                send(f"{line}; echo {label}$?")
                reply = until(prompt)
                if (label + "0").encode() not in reply.splitlines():
                    raise RuntimeError(f"failed {line!r}\n{reply[-900:].decode(errors='replace')}")
                # pkg can return zero after failing to spawn a script.
                if any(msg in reply for msg in (b"pkg:", b"pkg-static:", b"ldconfig:")):
                    raise RuntimeError(f"unexpected diagnostic during {line!r}, see {log}")
                if line.endswith("tree --version") and b"tree v" not in reply:
                    raise RuntimeError("missing installed tree version")
            send("sync && /sbin/reboot -pq")
            until(b"System halted")
            if guest.wait(timeout=5):
                raise RuntimeError("QEMU failed at shutdown")
        finally:
            if guest.poll() is None:
                guest.kill()
    print(f"{log.name} passed {len(commands)} commands, login {elapsed:.2f}s, "
          f"total {time.monotonic() - start:.2f}s", flush=True)


def main(cpu, argv):
    if sum(part.count("@DISK@") for part in argv) != 1:
        sys.exit("expected exactly one disposable disk placeholder")
    build = Path(".build/pkg")
    with tempfile.TemporaryDirectory(dir=build) as tmp:
        disk = str(Path(tmp) / "test.raw")
        argv = [part.replace("@DISK@", disk) for part in argv]
        prepare = [sys.executable, "Tools/data-disk.py", "--packages", disk]
        subprocess.run(prepare, check=True)
        for name, commands in (("install", INSTALL), ("reopen", REOPEN)):
            log = build / f"{cpu}-{name}.log"
            try:
                boot(argv, commands, log)
                subprocess.run([*prepare, "--check"], check=True)
            except (OSError, RuntimeError, subprocess.SubprocessError) as exc:
                sys.exit(f"{cpu} {name} failed, see {log}\n{exc}")


if __name__ == "__main__":
    main(sys.argv[1], sys.argv[2:])
