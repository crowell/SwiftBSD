"""Run a bounded serial session against an actual FreeBSD userland."""
import os
import select
import subprocess
import sys
import time

world = sys.argv[1] == "--world"
single_user = world or sys.argv[1] == "--init"
argv = sys.argv[2:] if single_user else sys.argv[1:]
commands = (b'echo "shell=$((13*7))"\n/rescue/echo external\n/bin/ls -1 /\n'
            b'/bin/cat /etc/motd\necho status=$?\n/usr/bin/uname -sr\n')
commands += (b"trap 'echo caught-USR1' USR1; kill -USR1 $$; echo resumed=$?\n"
             b'/bin/sleep 0.3 & bg=$!; wait $bg; echo waited=$?\n'
             b'/bin/sleep 30 & bg=$!; kill -KILL $bg; wait $bg; echo killed=$?\n'
             b'/bin/freebsd-version -u\n/usr/bin/rot13 < /etc/motd\n'
             b'/bin/cat /etc/pwd.db | /bin/cat | /usr/bin/wc -c\n'
             b"/bin/sh -c 'echo $(/bin/echo nested | /usr/bin/tr a-z A-Z)'\n"
             b'/bin/echo piped | /usr/bin/tr a-z A-Z | /bin/cat\n'
             b'echo first >/tmp/demo\necho second >>/tmp/demo\n'
             b'/bin/cp /tmp/demo /tmp/copy && /bin/cat /tmp/copy\n'
             b'/bin/rm /tmp/demo /tmp/copy && echo removed=$?\n'
             b'/bin/sleep 0.01 && echo slept=$?\n')
commands += (b'/bin/mkdir -p /tmp/a/b && cd /tmp/a/b && /bin/pwd\n'
             b'cd / && /bin/rmdir /tmp/a/b /tmp/a && echo cleaned=$?\n')
if world:
    # FreeBSD ships no /etc/motd in base.txz. Keep this boot free of custom
    # files in /etc and exercise programs absent from the compact image.
    commands = commands.replace(b'/bin/cat /etc/motd', b'/bin/cat /etc/shells')
    commands = commands.replace(b'/usr/bin/rot13 < /etc/motd', b'echo FreeBSD | /usr/bin/rot13')
    commands += (b'/sbin/sysctl hw.pagesize\n/usr/bin/basename /usr/bin/full-tree\n'
                 b'test -f /etc/rc.d/NETWORKING && test -f /usr/share/misc/termcap && '
                 b'test -L /etc/termcap && echo base-ok\n')
if single_user:
    commands = b'\necho "pid=$$ parent=$PPID"\n' + commands + b'/usr/bin/id\n/bin/ps -axo pid,ppid,comm\n/sbin/reboot -pq\n'
else:
    commands += b'exit 0\n'

with subprocess.Popen(argv, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                      stderr=subprocess.STDOUT) as guest:
    output = b""
    sent = False
    deadline = time.monotonic() + 90
    try:
        while time.monotonic() < deadline:
            if not select.select([guest.stdout], [], [], 1)[0]:
                continue
            block = os.read(guest.stdout.fileno(), 4096)
            if not block:
                break
            sys.stdout.buffer.write(block)
            sys.stdout.buffer.flush()
            output += block
            if b"FAIL " in output or len(output) > 1024 * 1024:
                sys.exit("Guest reported a fault or exceeded the serial output budget")
            ready = (b"RETURN for /bin/sh:" in output if single_user
                     else output.count(b"/bin/sh via ld-elf.so.1 entry=") == 2)
            if not sent and ready:
                guest.stdin.write(commands)
                guest.stdin.flush()
                sent = True
        else:
            sys.exit("Timed out waiting for the guest to power off")
        status = guest.wait(timeout=2)
    finally:
        if guest.poll() is None:
            guest.kill()
    lines = output.replace(b"\r", b"").splitlines()
    if status or not sent:
        sys.exit("Unexpected guest exit")
    if single_user:
        required = [b"pid=2 parent=1", b"System halted", b"uid=0(root) gid=0(wheel) groups=0(wheel)"]
        rows = [line.split() for line in lines]
        for record in [b"1 0 init", b"2 1 sh", b"3 2 ps"]:
            if record.split() not in rows:
                sys.exit("Missing process " + repr(record))
    else:
        if lines.count(b"exit=0x0") != 3:
            sys.exit("Unexpected user exit status")
        required = [b"hello SwiftBSD", b"FreeBSD shell", b"42", b"/"]
    if world:
        required += [b"FreeBSD base mounted read-only", b"hw.pagesize: 4096", b"full-tree",
                     b"base-ok", b"SerrOFQ"]
    else:
        required += [b"Welcome to SwiftBSD.", b"Jrypbzr gb FjvsgOFQ."]
    required += [b"shell=91", b"external", b"etc", b"rescue", b"/tmp/a/b", b"cleaned=0",
                 b"status=0", b"FreeBSD 15.2-RELEASE", b"PIPED", b"first", b"second",
                 b"removed=0", b"slept=0", b"caught-USR1", b"resumed=0", b"waited=0", b"killed=137",
                 b"15.2-RELEASE", b"NESTED"]
    if b"40960" not in [line.strip() for line in lines]:
        sys.exit("Pipeline lost data crossing the 16 KiB pipe capacity")
    for expected in required:
        if expected not in lines:
            sys.exit("Missing guest output " + repr(expected))
