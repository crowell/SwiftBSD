"""Run a bounded serial session against an actual FreeBSD userland."""
import os
import select
import subprocess
import sys
import time

if sys.argv[1] in ("--vm", "--vm-smp", "--drivers"):
    marker = b"Driver bus checks passed" if sys.argv[1] == "--drivers" else b"VM checks passed"
    guest = subprocess.run(sys.argv[2:], stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                           stderr=subprocess.STDOUT, timeout=60)
    sys.stdout.buffer.write(guest.stdout)
    lines = guest.stdout.splitlines()
    if sys.argv[1] == "--vm-smp":
        cpus = int(sys.argv[sys.argv.index("-smp") + 1])
        if f"SMP lock handoffs passed CPUs={cpus:#x}".encode() not in lines:
            sys.exit("Missing SMP lock handoffs on the requested CPUs")
        if f"SMP address spaces passed CPUs={cpus:#x}".encode() not in lines:
            sys.exit("Missing SMP address space checks on the requested CPUs")
    if (guest.returncode or marker not in lines or
            lines.count(b"exit=0x0") != 2 or b"FAIL " in guest.stdout):
        sys.exit("Guest checks or subsequent user-mode execution failed")
    sys.exit(0)

pc = {"--native-ahci-login-ufs": b"AHCI SATA", "--native-nvme-login-zfs": b"NVMe"}.get(sys.argv[1])
native_rw = pc is not None or sys.argv[1] in ("--native-rw-login-ufs", "--native-rw-login-zfs")
native_login = native_rw or sys.argv[1] in ("--native-login-ufs", "--native-login-zfs")
profile = sys.argv[1].replace("-rw-login-", "-").replace("-login-", "-")
if pc:
    profile = profile.replace("-ahci-", "-").replace("-nvme-", "-")
native = {"--native-ufs": b"UFS2", "--native-zfs": b"ZFS"}.get(profile)
system = sys.argv[1] == "--system"
login = system or native_login or sys.argv[1] == "--login"
world = login or sys.argv[1] in ("--world", "--vm-full")
init = world or sys.argv[1] == "--init"
argv = sys.argv[2:] if init or native else sys.argv[1:]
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
if native:
    # This file is written only by bsdinstall's post-install script.
    commands += b"/bin/cat /etc/hostname\n"
    if pc:
        commands += (b"echo native-''write-ok >/root/storage-test && sync && "
                     b"cat /root/storage-test && rm /root/storage-test && echo native-''remove-ok\n")
if init:
    # A foreground child stops itself. The parent must observe WUNTRACED,
    # regain the terminal, and resume the child in the foreground.
    commands += (b"/bin/sh -c '(sleep 0.1; echo woke) | { read -t 2 value; echo got=$value result=$?; }'\n"
                 b"/bin/sh -c 'sleep 1.6 | { read -t 1 value; echo timeout=$?; }'\n"
                 b"/bin/sh -c 'kill -STOP $$; echo foreground-ok'\njobs\nfg\necho fg-exit=$?\n"
                 b"/bin/sleep 30 & bg=$!; kill -STOP $bg; kill -KILL $bg; wait $bg; echo stop-kill=$?\n")
if world:
    # FreeBSD ships no /etc/motd in base.txz. Keep this boot free of custom
    # files in /etc and exercise programs absent from the compact image.
    commands = commands.replace(b'/bin/cat /etc/motd', b'/bin/cat /etc/shells')
    commands = commands.replace(b'/usr/bin/rot13 < /etc/motd', b'echo FreeBSD | /usr/bin/rot13')
    commands += (b"/bin/sh -c 'x=$(printf \"%05000d\" 0); /bin/echo \"$x\" | /usr/bin/wc -c'\n"
                 b"/bin/cpuset -g && echo affinity=$?\n"
                 b"/usr/bin/grep '^root:' /etc/passwd | /usr/bin/awk -F: '{print $1, $7}'\n"
                 b"printf 'walnut\\napple\\ncherry\\n' | /usr/bin/sort -S 1K | /usr/bin/tr -d '\\n'; echo\n"
                 b"/sbin/sysctl hw.availpages\n"
                 b"LD_SHOW_AUXV=1 ps -axo pid,nice,class,comm\n"
                 b'/sbin/mount\n/bin/df -kiT / /tmp /dev\n'
                 b'/sbin/sysctl hw.pagesize\n/usr/bin/basename /usr/bin/full-tree\n'
                 b'test -f /etc/rc.d/NETWORKING && test -f /usr/share/misc/termcap && '
                 b'test -L /etc/termcap && echo base-ok\n')
if login:
    commands += (b"test -r /etc/rc.conf && test -r /etc/fstab && echo site-ok\n"
                 b"test -s /var/run/os-release && test -L /etc/motd && test -s /etc/motd && test -s /var/msgs/bounds && echo late-rc-ok\n"
                 b"/sbin/rcorder /etc/rc.d/* 2>/dev/null | /usr/bin/grep '^/etc/rc.d/mountcritlocal$'\n")
if system:
    commands += (b"/sbin/ifconfig vtnet0 | grep -q 'inet 10.0.2.15 ' && echo nic-ok\n"
                 b"/sbin/route -n get default | grep -q 'gateway: 10.0.2.2' && echo route-ok\n"
                 b"/usr/bin/netstat -rn -f inet | grep -q default && echo netstat-ok\n"
                 b"/rescue/ping -4 -n -c 1 10.0.2.2 && echo ping-ok\n"
                 b"echo swiftbsd-data-ok > /data/check && sync && cat /data/check && rm /data/check\n")
if init:
    commands = b'\necho "pid=$$ parent=$PPID"\n' + commands + b'/usr/bin/id\n/bin/ps -axo pid,ppid,comm\n/sbin/reboot -pq\n'
else:
    commands += b'exit 0\n'

started = time.monotonic()
with subprocess.Popen(argv, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                      stderr=subprocess.STDOUT) as guest:
    output = b""
    sent = False
    user_sent = False
    deadline = time.monotonic() + (750 if login else 180 if world else 120)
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
            ready = (b"RETURN for /bin/sh:" in output if init
                     else output.count(b"/bin/sh via ld-elf.so.1 entry=") == 2)
            if login:
                if b"Login incorrect" in output or b"getty repeating" in output:
                    sys.exit("FreeBSD console login failed")
                if not user_sent and b"login: " in output:
                    print(f"QEMU to login in {time.monotonic() - started:.2f}s", file=sys.stderr, flush=True)
                    for marker in (b"sysctl: unknown oid", b"route: ", b"/etc/rc: WARNING:",
                                   b"Exec format error", b"Function not implemented", b"Invalid argument"):
                        if marker in output:
                            sys.exit("Unexpected startup diagnostic " + repr(marker))
                    # An isolated, fresh release image has no configured password.
                    guest.stdin.write(b"root\r")
                    guest.stdin.flush()
                    user_sent = True
                ready = user_sent and b"root@swiftbsd:~ # " in output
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
    if init:
        required = [b"pid=2 parent=1", b"System halted", b"uid=0(root) gid=0(wheel) groups=0(wheel)"]
        rows = [line.split() for line in lines]
        records = [b"1 0 init", b"2 1 sh", b"3 2 ps"]
        if login:
            required = [b"pid=3 parent=2", b"System halted",
                        b"uid=0(root) gid=0(wheel) groups=0(wheel),5(operator)"]
            required += [b"Starting file system checks:", b"site-ok", b"Mounting late filesystems:.", b"late-rc-ok", b"/etc/rc.d/mountcritlocal"]
            if system:
                required += [b"Mounted /data on virtio-blk", b"IPv4 online", b"nic-ok", b"route-ok", b"netstat-ok", b"ping-ok", b"swiftbsd-data-ok"]
            records = [b"1 0 init", b"2 1 login", b"3 2 sh", b"4 3 ps"]
        required += [b"got=woke result=0", b"timeout=142", b"foreground-ok", b"fg-exit=0", b"stop-kill=137"]
        for record in records:
            if record.split() not in rows:
                sys.exit("Missing process " + repr(record))
    else:
        if lines.count(b"exit=0x0") != 3:
            sys.exit("Unexpected user exit status")
        required = [b"hello SwiftBSD", b"FreeBSD shell", b"42", b"/"]
    if native:
        # Require boot1.efi to pass control to the expected native loader,
        # then require the actual installed file content from /bin/cat.
        block = output.find(b">> FreeBSD EFI boot block")
        loader = output.find(b"Loader path: /boot/loader.efi")
        loaded = output.find(b"SwiftBSD: loaded FreeBSD files from " + native)
        if not 0 <= block < loader < loaded < output.find(b"FreeBSD user /sbin/init" if native_login else b"FreeBSD user /rescue/echo"):
            sys.exit("Missing FreeBSD boot1.efi or native filesystem handoff")
        required += [b"swiftbsd-native"]
    if world:
        if sys.argv[1] == "--vm-full":
            required += [b"VM immutable text passed", b"VM checks passed"]
        if b"5001" not in [line.strip() for line in lines]:
            sys.exit("Long execve argument did not survive page boundaries")
        if native_login:
            if not any(b"hw.availpages: " + str(278528 + extra * 32768).encode() in lines
                       for extra in range(17)):
                sys.exit("Invalid native EFI frame bank size")
        else:
            required += [b"hw.availpages: 65536"]
        required += [b"affinity=0", b"pid -1 mask: 0", b"hw.pagesize: 4096", b"full-tree",
                     b"base-ok", b"SerrOFQ", b"applecherrywalnut", b"root /bin/sh",
                     b"AT_EXECPATH:\t/bin/ps", b"AT_CANARYLEN:\t64"]
        if native_rw:
            if pc:
                if not any(line.startswith(pc + b" boot controller ") for line in lines):
                    sys.exit("Missing native boot controller " + repr(pc))
                required += [b"native-write-ok", b"native-remove-ok"]
            ufs_device = b"/dev/ada0p2" if pc else b"/dev/vtbd0p2"
            source, fs = (b"zroot/ROOT/default", b"zfs") if native == b"ZFS" else (ufs_device, b"ufs")
            required += [b"Mounted " + source + b" on / (" + fs + b", read/write)",
                         source + b" on / (" + fs + b", local, nosuid)"]
        else:
            required += [b"FreeBSD base mounted read-only", b"base on / (swiftbsd, local, nosuid, read-only)"]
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
