"""Boot a staged image in QEMU and check stock FreeBSD desktop programs."""
import argparse
from contextlib import ExitStack
import os
from pathlib import Path
import select
import shutil
import subprocess
import sys
import tempfile
import time

sys.dont_write_bytecode = True
from stage import BUILD, PROJECT, repository
sys.path.insert(0, str(PROJECT / "Tests"))
from Display import Session


# Keep version output and command status checks separate. The guest shell
# echoes the command itself, which cannot satisfy either whole-line check.
CHECKS = (
    ("bin/xfconf-query --version", b"xfconf-query "),
    ("lib/xfce4/xfconf/xfconfd --version", b"Xfconfd "),
    ("libexec/Xorg -version", b"X.Org X Server "),
    ("bin/xkbcomp -version", b"xkbcomp "),
    ("bin/dbus-daemon --version", b"D-Bus Message Bus Daemon "),
)


DISK_TOOL = PROJECT / "Tools" / "data-disk.py"


def cpu_option(parser):
    parser.add_argument("--cpus", type=int, choices=range(1, 5), default=1,
                        help="number of virtual CPUs (default 1)")


def disk_option(parser):
    parser.add_argument("--disk-gib", type=int, metavar="N",
                        help="new package disk size in GiB (4-64, default 16 for online and smoke boots)")


def package_disk_defaults(parser, args, project, hold):
    """Resolve a default package image without creating it during preflight."""
    args.expand_from = None
    if args.disk_gib is not None and (not args.packages or not 4 <= args.disk_gib <= 64):
        parser.error("--disk-gib requires --packages and a whole number from 4 through 64")
    if not args.packages:
        return
    if args.disk_gib is None and (args.online or not hold):
        args.disk_gib = 16
    if not hold or args.data_disk is not None:
        return
    profile = "repo" if args.online else "pkg"
    original = project / ".local" / f"xfce-{profile}-{args.arch}.raw"
    expanded = original.with_suffix(".v7.raw")
    if original.parent.is_symlink() or original.is_symlink() or expanded.is_symlink():
        parser.error("refusing a linked default package disk or .local directory")
    # Keep using the copy even if the original was subsequently archived.
    if expanded.exists():
        if not expanded.is_file() or expanded.stat().st_size < (4 << 30):
            parser.error(f"invalid expanded package disk at {expanded}")
        args.data_disk = expanded
    elif args.disk_gib and original.is_file() and original.stat().st_size == (1536 << 20):
        args.data_disk = expanded
        args.expand_from = original
    else:
        args.data_disk = original


def expand_package_disk(args):
    if args.expand_from:
        print(f"Copying package snapshots to {args.data_disk} ({args.disk_gib} GiB). "
              f"Keeping {args.expand_from} unchanged. Stop any other VM using it.", flush=True)
        subprocess.run([sys.executable, DISK_TOOL, "--desktop", "--size-gib", str(args.disk_gib),
                        "--expand-to", args.data_disk, args.expand_from], check=True)


def prepare_disk(args, serial):
    disk = args.data_disk if args.hold else serial.parent / "smoke.raw"
    if "," in str(disk):
        raise ValueError("QEMU data disk paths cannot contain commas")
    options = ["--desktop"] if args.packages else []
    if args.disk_gib:
        options += ["--size-gib", str(args.disk_gib)]
        if args.hold and disk.is_file() and disk.stat().st_size != (args.disk_gib << 30):
            print(f"Reusing {disk} at its existing size. --disk-gib only sizes new disks. "
                  "Use Tools/data-disk.py --expand-to to make a larger copy.", flush=True)
    subprocess.run([sys.executable, DISK_TOOL, *options, disk], check=True)
    return disk


def command(args, directory, serial, http=None):
    arm = args.arch == "arm64"
    out = BUILD if arm else BUILD / "x86_64"
    executable = "qemu-system-aarch64" if arm else "qemu-system-x86_64"
    qemu = args.qemu or shutil.which(executable) or out / "utm-qemu"
    default = "base.elf" if arm else "Full.img"
    if args.x11:
        default = "x11.elf" if arm else "X11.img"
    if args.xfce:
        default = "xfce.elf" if arm else "Xfce.img"
    if args.accel == "hvf":
        default = "xfce-hvf.elf" if args.xfce else "x11-hvf.elf"
    if args.system:
        default = ("xfce-system-hvf.elf" if args.accel == "hvf" else "xfce-system.elf") if arm else "XfceSystem.img"
    if args.packages:
        default = ("xfce-packages-hvf.elf" if args.accel == "hvf" else "xfce-packages.elf") if arm else "XfcePackages.img"
    kernel = args.kernel or out / default
    volume = directory / ("xfce-pkg.img" if args.packages else "xfce.img" if args.xfce else "probe.img")
    for path in (kernel, volume):
        if not path.is_file() or "," in str(path):
            raise ValueError(f"missing or unsupported path: {path}")
    flags = [qemu, "-accel", args.accel, "-smp", str(getattr(args, "cpus", 1)), "-m", "6G" if args.packages else "2G",
             "-no-reboot", "-monitor", "none", "-qmp", "stdio", "-serial", "pipe:" + str(serial)]
    if not args.hold or args.vnc is not None or getattr(args, "boot_check", None):
        flags += ["-display", "none"]
    if args.vnc is not None:
        flags += ["-vnc", f"127.0.0.1:{args.vnc}"]
    address = "0x80000000" if arm else "0x48000000" if args.packages else "0x40000000"
    flags += ["-device", f"loader,file={volume},addr={address},force-raw=on"]
    if arm:
        hvf = args.accel == "hvf"
        flags += ["-machine", "virt,gic-version=3" if hvf else "virt,gic-version=2",
                  "-cpu", "host" if hvf else "max", "-kernel", kernel]
        if hvf or args.xfce:
            flags += ["-device", "virtio-rng-device"]
    else:
        flags += ["-machine", "pc,max-ram-below-4g=3G" if args.packages else "pc", "-cpu", "max,-avx,-fsgsbase",
                  "-drive", f"file={kernel},format=raw,if=ide,snapshot=on"]
    if not args.x11:
        return flags + ["-nic", "none"]
    if getattr(args, "gpu", "ramfb") == "virtio":
        flags += ["-device", "virtio-gpu-device,xres=1024,yres=768"]
        if args.hold and args.vnc is None and sys.platform == "darwin":
            flags += ["-display", "cocoa,zoom-to-fit=on"]
    else:
        flags += ["-device", "ramfb"]
    if args.system:
        disk = prepare_disk(args, serial)
        nic = "virtio-net-device" if arm else "virtio-net-pci,disable-modern=on,addr=0x06"
        block = "virtio-blk-device" if arm else "virtio-blk-pci,disable-modern=on,addr=0x05"
        external = (args.hold or args.online) and not getattr(args, "boot_check", None)
        net = "user,id=net0" + ("" if external else ",restrict=on")
        if http is not None:
            # Only this guest destination may reach our ephemeral loopback server.
            net += f",guestfwd=tcp:10.0.2.100:8080-tcp:127.0.0.1:{http.server_port}"
        flags += ["-netdev", net,
                  "-device", nic + ",netdev=net0",
                  "-drive", f"if=none,id=storage,format=raw,file={disk}",
                  "-device", block + ",drive=storage,serial=" + ("SwiftBSD-pkg3" if args.packages else "SwiftBSD-data")]
    else:
        flags += ["-nic", "none"]
    if arm:
        return flags + ["-global", "virtio-mmio.force-legacy=true",
                        "-device", "virtio-keyboard-device", "-device", "virtio-tablet-device"]
    return flags + ["-vga", "none"]


class Console:
    def __init__(self, session, reader, sender, started):
        self.started = started
        self.session = session
        self.reader = reader
        self.sender = sender
        self.log = bytearray()

    def send(self, line):
        data = line.encode("ascii") + b"\n"
        if os.write(self.sender, data) != len(data):
            raise RuntimeError("short UART write")

    def until(self, text, start=0, timeout=None):
        """Wait for a marker or drain the serial port for a bounded interval."""
        if text is None and timeout is None:
            raise ValueError("a serial drain needs a timeout")
        end = time.monotonic() + timeout if timeout else None
        while text is None or text not in self.log[start:]:
            if end is not None and time.monotonic() >= end:
                return False
            if time.monotonic() > self.session.deadline:
                raise TimeoutError(f"waiting for {text!r}")
            if select.select([self.reader], [], [], 0.1)[0]:
                data = os.read(self.reader, 65536)
                self.log.extend(data.replace(b"\r", b""))
                if b"FAIL " in self.log or b"Fatal server error:" in self.log or len(self.log) > 1 << 20:
                    # The kernel prints exception registers after the failure marker.
                    # Collect the rest of this diagnostic before stopping QEMU.
                    if b"FAIL " in self.log:
                        time.sleep(0.15)
                        if select.select([self.reader], [], [], 0)[0]:
                            self.log.extend(os.read(self.reader, 8192))
                    raise RuntimeError("guest error or console overflow")
            elif self.session.guest.poll() is not None:
                raise RuntimeError(f"QEMU stopped while waiting for {text!r}")

        return True

    def run(self, line, expected=b"", diagnostic=False, quiet=False):
        start = len(self.log)
        self.send(line)
        self.send("echo result=$?")
        self.until(b"\nresult=", start)
        self.until(b" # ", self.log.index(b"\nresult=", start))
        result = bytes(self.log[start:])
        if diagnostic:
            print(result.decode("utf-8", "replace"))
        elif b"\nresult=0\n" not in result or expected not in result:
            raise RuntimeError(f"guest command failed: {line}")
        elif not quiet:
            print("PASS", line)
        return result


def input_events(console, directory, before):
    # Xev subscribes on the root window. Wait for real motion outside the
    # client before clicking there, so startup speed cannot hide a key event.
    start = len(console.log)
    console.send("xev -root -event keyboard -event mouse &")
    console.send("events=$!")
    for i in range(24):
        console.session.pointer(80 + i % 2, 120, False)
        if console.until(b"MotionNotify event", start, timeout=0.25):
            break
    else:
        raise RuntimeError("no X pointer motion")
    console.session.click(80, 112)
    console.session.key("a")
    for event in (b"ButtonPress event", b"ButtonRelease event", b"KeyPress event",
                  b"KeyRelease event", b"keysym 0x61, a"):
        if not console.until(event, start, timeout=4):
            raise RuntimeError(f"missing X input {event!r}")
    # Restrict the comparison to each eye to exclude the pointer itself.
    for _ in range(25):
        after = console.session.capture()
        def changed(x):
            return sum(before[i:i+3] != after[i:i+3] for y in range(240, 460)
                       for i in range((1024 * y + x) * 3, (1024 * y + x + 210) * 3, 3))
        if changed(300) > 500 and changed(510) > 500:
            break
        time.sleep(0.1)
    else:
        raise RuntimeError("the X client did not track the pointer")
    console.session.shot.replace(directory / "moved.ppm")
    console.run("kill $events")
    print("PASS X pointer tracking, button and keyboard events")


def start_xorg(console, kms=False):
    from session import KMS_CONFIG, XORG_CONFIG
    config = KMS_CONFIG if kms else XORG_CONFIG
    console.send("cat >/tmp/xorg.conf <<EOF\n" + config + "EOF")
    console.send("export DISPLAY=:1")
    console.send("/usr/local/libexec/Xorg :1 -dumbSched -config /tmp/xorg.conf -nolock -noreset -nolisten tcp "
                 "-logfile /tmp/Xorg.log -verbose 3 &")
    console.send("server=$!")
    if kms:
        console.run("i=0; until xdpyinfo >/dev/null 2>&1; do kill -0 $server || break; "
                    "i=$((i+1)); test $i -lt 50 || break; sleep .1; done; xrandr",
                    b"Virtual-1 connected")
    else:
        console.until(b"scfb: SaveScreen done\n")
        console.run("xdpyinfo", b"1024x768 pixels")


def xeyes(console, directory):
    console.run("xsetroot -solid '#237b96'")
    console.send("xeyes -geometry 420x220+300+240 &")
    console.send("eyes=$!")
    # Inspect the actual 1024x768 Xorg scan-out. Check the root color and
    # substantial white and black regions in each half of the X client.
    until = time.monotonic() + 12
    while time.monotonic() < until:
        frame = console.session.capture()
        if frame[:3] == b"\x23\x7b\x96":
            eyes = [b"".join(frame[(y * 1024 + x) * 3:(y * 1024 + x + 210) * 3]
                             for y in range(240, 460)) for x in (300, 510)]
            if all(eye.count(b"\xff" * 3) > 10000 and eye.count(b"\x00" * 3) > 1000 for eye in eyes):
                break
        time.sleep(0.1)
    else:
        raise RuntimeError("could not verify the xeyes window and root background")
    screenshot = directory / "xeyes.ppm"
    console.session.shot.replace(screenshot)
    print("PASS Xorg framebuffer", screenshot)
    input_events(console, directory, frame)


def type_in_editor(console, directory, program):
    # Only the disposable online guest accepts injected input. Wait for the
    # editor to open the buffer and for xfwm4 to focus its actual window.
    import re
    from session import wait_for_focus, windows

    title = "test-" + program
    ready = "/tmp/" + program + "-ready"
    path = "/data/" + program + "-keys"
    console.send(f'xfce4-terminal --disable-server --title={title} -x {program} '
                 f"""-c 'call writefile(["ready"], "{ready}")' {path} &""")
    console.run(f'i=0; while ! test -s {ready} && test $i -lt 30; do sleep 1; i=$((i+1)); done; test -s {ready}')
    identity = re.compile(rb'(0x[0-9a-f]+) "' + title.encode() + rb'": \("xfce4-terminal"')
    tree = windows(console, directory, identity.search, title)
    window = identity.search(tree).group(1)
    wait_for_focus(console, window)
    session = console.session
    # TCG can be slow enough for a terminal query to prompt for Return.
    session.key("ret")
    session.key("esc")
    session.type("gg0i" + program + " keyboard test")
    session.key("esc")
    # ZZ writes and quits without passing the expected text to a shell.
    for _ in range(2):
        session.send("send-key", **{"keys": [dict(type="qcode", data=k) for k in ("shift", "z")],
                                     "hold-time": 18})
        time.sleep(0.15)
    windows(console, directory, lambda t: window + b' "' not in t, title + " exit")
    console.run("cat " + path, b"\n" + program.encode() + b" keyboard test\n")


def editors(console, directory):
    # Exercise the package client and normal interactive editors on an
    # Xfce Terminal PTY. Commands only exit after saving an actual buffer.
    import shlex
    for command in (
        'pkg install -qy neovim vim >/tmp/edit-install 2>&1 || exit 1',
        'nvim -u NONE -i NONE -n -c \'call setline(1, "Neovim")\' -c "wq! /data/nvim-test" || exit 2',
        'vim -Nu NONE -i NONE -n -c \'call setline(1, "Vim")\' -c "wq! /data/vim-test" || exit 3',
    ):
        console.run("echo " + shlex.quote(command) + " >>/tmp/edit-test", quiet=True)
    console.send("""xfce4-terminal --disable-server -x /bin/sh -c 'sh /tmp/edit-test; echo $? >/tmp/edit-status' &""")
    console.run("i=0; while ! test -s /tmp/edit-status && test $i -lt 420; do sleep 1; i=$((i+1)); done")
    console.run('cat /tmp/edit-install /tmp/edit-status && test "$(cat /tmp/edit-status)" = 0')
    for program in ("nvim", "vim"):
        type_in_editor(console, directory, program)
    check_editors(console)
    print("PASS FreeBSD pkg installed Neovim and Vim and both saved files in Xfce Terminal")


def check_editors(console):
    console.run("pkg info -e neovim && pkg info -e vim")
    console.run("cat /data/nvim-test /data/vim-test", b"\nNeovim\nVim\n")
    console.run("cat /data/nvim-keys /data/vim-keys", b"\nnvim keyboard test\nvim keyboard test\n")


def verify_firefox(console):
    console.run("df -hi /data && pkg info -e firefox && test -x /usr/local/bin/firefox")
    console.run("test /usr/local/bin/libdeflate-gzip -ef /usr/local/bin/libdeflate-gunzip")
    console.run("id messagebus && pkg check -d -a -q && pkg check -s -a -q")
    console.run("sync")


def install_firefox(console, *, keyboard=False):
    # Run the real pkg in a terminal child. Keep its long progress log off
    # the bounded UART buffer and off the small volatile /tmp filesystem.
    started = time.monotonic()
    command = "pkg install -y firefox >/data/firefox.log 2>&1; echo $? >/tmp/firefox-status"
    if keyboard:
        console.run(f"echo '{command}' >/tmp/install-firefox", quiet=True)
        console.session.type("sh /tmp/install-firefox\r")
    else:
        console.send(f"xfce4-terminal --disable-server -x /bin/sh -c '{command}' &")
    console.run("while ! test -s /tmp/firefox-status; do sleep 1; done")
    console.run("tail -c 2048 /data/firefox.log", diagnostic=True)
    console.run('test "$(cat /tmp/firefox-status)" = 0')
    # pkg can exit zero after errors while committing the SQLite database.
    console.run("test -s /data/firefox.log && ! grep -Ei 'sqlite error|Cannot install .*installed as .*pkgnew' /data/firefox.log")
    print(f"Firefox installation in Xfce Terminal took {time.monotonic() - started:.2f} s", flush=True)
    verify_firefox(console)


def graphics(console, directory, args, http=None):
    if args.xfce:
        from session import prepare, launch, exercise, check_http
        prepare(console, persistent=args.packages)
    kms = getattr(args, "gpu", "ramfb") == "virtio"
    start_xorg(console, kms)
    if args.xfce:
        launch(console, directory, kms=kms)
        if kms:
            from session import follow_display
            follow_display(console)
            if getattr(args, "resize_test", False):
                import resize
                resize.exercise(console, directory, args.resize_socket)
        if args.reopen and args.online_firefox:
            console.run("firefox --version", b"\nMozilla Firefox ")
            console.run("firefox --help", b"\nUsage: firefox [ options ... ] [URL]\n")
            if args.firefox_gui:
                from session import check_firefox
                check_firefox(console, directory)
                return
        if args.apps:
            from session import open_desktop_apps
            open_desktop_apps(console, directory, interactive=args.hold)
        if args.hold and args.firefox:
            from session import launch_firefox
            launch_firefox(console, directory, terminal_open=args.apps)
        if args.packages and not args.hold and not args.reopen:
            # Grow in 64 KiB writes past the former 16 MiB limit.
            # A nonzero first byte detects lost data during relocation.
            console.run("(printf S && dd if=/dev/zero bs=65536 count=512 && printf F) >/data/large")
            console.run("cksum </data/large && sync", b"3645778696 33554434")
            if args.online:
                start = time.monotonic()
                log = console.run("pkg update -f", b"packages processed.")
                for line in log.splitlines():
                    if b"FreeBSD-ports repository update completed." in line:
                        print(line.decode(), f"({time.monotonic() - start:.2f} s)", flush=True)
                catalogue_check(console)
                if args.online_firefox:
                    install_firefox(console)
                    return
            else:
                console.run("pkg update -f")
            console.run("pkg install -y tree jq")
            console.run("pkg info -e oniguruma && pkg check -s -a")
            console.run("echo '[21,21]' | jq -M add", b"\n42\n")
            console.run("tree /usr/local/bin | grep xfce4-terminal")
            console.run("pkg delete -y tree && pkg autoremove -y")
            if not args.online:
                package_flags(console, reopen=False)
            if args.online:
                # zip is absent from the staged package set. Run pkg in a
                # real terminal child after Xfce and its D-Bus session start.
                console.send("""xfce4-terminal --disable-server -x /bin/sh -c 'pkg install -y zip > /tmp/zip-install 2>&1; echo $? >/tmp/zip-status' &""")
                console.run("i=0; while ! test -s /tmp/zip-status && test $i -lt 90; do sleep 1; i=$((i+1)); done")
                console.run('cat /tmp/zip-install && test "$(cat /tmp/zip-status)" = 0')
                console.run("echo quarterly >/tmp/msg && zip -jq /tmp/msg.zip /tmp/msg && tar -xOf /tmp/msg.zip msg", b"\nquarterly\n")
                console.run("pkg info -e zip && pkg check -s -a && pkg delete -y zip")
                # fd-find ships a Rust executable larger than an ordinary
                # v3 slot. Retain it for an independent process after reboot.
                console.run("pkg install -y fd-find && pkg check -s fd-find")
                console.run("fd --color=never -j 1 -t f '^xfce4-terminal$' /usr/local/bin", b"\n/usr/local/bin/xfce4-terminal\n")
                editors(console, directory)
            console.run("sync")
        if http is not None:
            check_http(console, directory, http)
        elif not args.apps and not args.hold:
            exercise(console, directory)
    else:
        xeyes(console, directory)
        if args.diagnose:
            diagnose(console)
    if getattr(args, "boot_check", None):
        # Exercise the installed desktop, including its persistent home.
        # The generated marker is unique to these two boots.
        token = args.boot_check
        path = f'"$HOME/.boot-check-{token}"'
        if args.reopen:
            console.run(f'test "$(cat {path})" = {token} && rm {path}')
        else:
            console.run(f'(set -C; echo {token} >{path}) && sync')
        return
    if args.hold:
        if args.vnc is not None:
            print(f"VNC listening on 127.0.0.1 port {5900 + args.vnc}")
        print("Close QEMU or press Enter in this terminal to shut down.", flush=True)
        # An unattended serial FIFO can fill up during interactive use and
        # stall the guest. Drain it even without a controlling terminal.
        watch = [console.reader]
        if sys.stdin.isatty():
            watch.append(sys.stdin)
        while console.session.guest.poll() is None:
            ready = select.select(watch, [], [], 0.25)[0]
            if console.reader in ready:
                data = os.read(console.reader, 65536)
                if b"FAIL " in data or b"Fatal server error:" in data:
                    raise RuntimeError(data[-500:].decode("utf-8", "replace"))
            if sys.stdin in ready:
                sys.stdin.readline()
                console.session.deadline = time.monotonic() + 120
                break
        else:
            return
    if not args.xfce:
        console.run("kill $eyes")
        console.run("kill $server && wait $server", b"Server terminated successfully")


def diagnose(console):
    print("Diagnostic only, these probes can fail")
    for program in ("xfce4-session", "xfwm4", "xfce4-panel"):
        console.run(program + " --version", diagnostic=True)


def catalogue_check(console):
    console.run('test "$(stat -f %z /data/pkgdb/repos/FreeBSD-ports/db)" -gt 16777216')
    console.run("pkg -o REPO_AUTOUPDATE=false search -q '^fd-find-'", b"\nfd-find-")


def package_flags(console, reopen):
    # Disposable Xfce package disks support persistent hard links. Change
    # only flags after both names have been committed to the first snapshot.
    if not reopen:
        console.run("ln /usr/local/bin/jq /data/jq-link && sync")
        console.run("chflags nodump /data/jq-link && sync")
    console.run("test /usr/local/bin/jq -ef /data/jq-link")
    console.run('test "$(stat -f %f /usr/local/bin/jq)" = 1 && test "$(stat -f %f /data/jq-link)" = 1')
    if reopen:
        console.run("chroot -u nobody / /bin/chflags dump /data/jq-link 2>&1 | grep -F '/data/jq-link: Operation not permitted'")
        console.run('test "$(stat -f %f /usr/local/bin/jq)" = 1')
        console.run('chflags dump /usr/local/bin/jq && test "$(stat -f %f /data/jq-link)" = 0')
        console.run("rm /data/jq-link")


def account_check(console, reopen):
    # Disposable disks only. Use real FreeBSD tools twice, covering initial
    # publication over the base and replacement of an existing disk inode.
    if not reopen:
        console.run("pw groupadd pkgsvc -g 64542")
        console.run("pw useradd pkgsvc -g pkgsvc -u 64542 -d /nonexistent -s /usr/sbin/nologin")
        console.run("pw usermod pkgsvc -c 'Package service'")
        console.run("! touch /etc/unrelated && ! mkdir /etc/pw.123456 && ! ln -s /tmp /etc/pw.123456")
        console.run("! chmod 644 /etc/master.passwd && ! chmod 644 /etc/spwd.db && ! rm -f /etc/group")
        console.run("! ln /etc/passwd /data/alias && ! ln /etc/shells /data/alias")
        console.run("mkdir -p /var/lib/pkgsvc /var/cache/pkgsvc /var/db/pkgsvc")
        console.run("mkdir /var/spool/pkgsvc && ! touch /var/spool/disallowed")
        console.run("echo state >/var/lib/pkgsvc/file && echo job >/var/spool/pkgsvc/job && sync")
    console.run("id pkgsvc", b"uid=64542(pkgsvc) gid=64542(pkgsvc)")
    console.run("getent passwd pkgsvc", b"Package service")
    console.run("cat /var/spool/pkgsvc/job", b"\njob\n")
    console.run('test "$(stat -f %u:%g:%p /etc/master.passwd)" = 0:0:100600')
    console.run('test "$(stat -f %u:%g:%p /etc/spwd.db)" = 0:0:100600')
    console.run("test -d /var/cache/pkgsvc && test -d /var/db/pkgsvc && cat /var/lib/pkgsvc/file", b"\nstate\n")


def smoke(args, directory, work):
    with ExitStack() as stack:
        def fifo(suffix):
            path = work / suffix
            os.mkfifo(path, 0o600)
            fd = os.open(path, os.O_RDWR | os.O_NONBLOCK)
            stack.callback(os.close, fd)
            return fd

        reader, sender = fifo("uart.out"), fifo("uart.in")
        http = None
        if args.http:
            from session import local_server
            http = local_server(stack)
        argv = command(args, directory, work / "uart", http)
        if getattr(args, "resize_test", False):
            # Keep the RFB server private, including on hosts with long TMPDIRs.
            private = stack.enter_context(tempfile.TemporaryDirectory(dir="/tmp"))
            args.resize_socket = Path(private) / "display"
            argv += ["-vnc", "unix:" + str(args.resize_socket)]
        started = time.monotonic()
        guest = stack.enter_context(subprocess.Popen(argv, stdin=subprocess.PIPE, stdout=subprocess.PIPE))
        stack.callback(guest.kill)
        session = Session(guest, work, work / "console.log")
        session.deadline = time.monotonic() + (3600 if args.online_firefox else 1000 if args.online else 360 if args.xfce else 120)
        console = Console(session, reader, sender, started)
        try:
            if args.system:
                console.until(b"login: ")
                print(f"FreeBSD login after {time.monotonic() - started:.2f} s", flush=True)
                console.send("root")
                console.until(b"root@swiftbsd:~ # ")
                if not all(text in console.log for text in
                           (b"FreeBSD base mounted", b"Mounted /data", b"IPv4 online")):
                    raise RuntimeError("missing base, storage or network device")
                console.run("test -s /etc/motd && test -s /var/run/os-release && test -s /var/msgs/bounds")
                console.run("/sbin/ifconfig vtnet0", b"inet 10.0.2.15")
                if not args.hold:
                    console.run("echo swiftbsd-ok >/data/xfce-test && sync && cat /data/xfce-test",
                                b"\nswiftbsd-ok\n")
            else:
                console.until(b"RETURN for /bin/sh")
                console.send("")
                console.until(b" # ")
                print(f"Single-user shell ready after {time.monotonic() - started:.2f} s", flush=True)
            if args.online:
                # Return unused jemalloc arenas promptly. pkg's catalogue
                # growth and the running desktop share a finite frame pool.
                console.send("export MALLOC_CONF=retain:false,narenas:1,dirty_decay_ms:0,muzzy_decay_ms:0")
                console.send("export PKG_CONFIG_FILE=/packages/online.conf")
                console.run("/usr/local/bin/pkg -vv", b"/usr/share/keys/pkg")
            elif args.packages:
                # Keep --local and offline regression runs on the signed
                # subset even though bare desktop logins use quarterly.
                console.send("export PKG_CONFIG_FILE=/packages/pkg.conf")
                console.run("/usr/local/bin/pkg -vv", b"file:///packages")
            if args.reopen and args.online_firefox:
                # Start a fresh Xfce session against the installed libraries.
                # The running desktop on the first boot still had the originals mapped.
                verify_firefox(console)
                print("PASS Firefox package integrity after cold boot")
            if args.packages and not args.hold and not args.online:
                account_check(console, args.reopen)
            if args.packages and args.reopen and not args.online_firefox and not args.hold:
                console.run("cksum </data/large", b"3645778696 33554434")
                console.run("rm /data/large")
                console.run("pkg info -e jq && pkg info -e oniguruma && pkg check -s -a")
                console.run("test ! -f /usr/local/bin/tree && test -x /usr/local/bin/xfce4-terminal")
                console.run("echo '[21,21]' | /usr/local/bin/jq -M add", b"\n42\n")
                if not args.online:
                    package_flags(console, reopen=True)
                if args.online:
                    catalogue_check(console)
                    check_editors(console)
                    console.run("/usr/local/bin/fd --color=never -j 1 -t f '^jq$' /usr/local/bin", b"\n/usr/local/bin/jq\n")
                    console.run("pkg delete -y fd-find")
                console.run("pkg delete -y jq && pkg autoremove -y && sync")
                console.send("/sbin/reboot -pq")
                console.until(b"System halted")
                if guest.wait(timeout=10):
                    raise RuntimeError("QEMU exited with an error")
                print("PASS Xfce package disk cold boot, verification and removal")
                return
            if args.accel == "hvf" and b"Timer preemption online" not in console.log:
                raise RuntimeError("GICv3 virtual timer did not initialize")
            console.send("export LD_LIBRARY_PATH=/usr/local/lib")
            console.send("export PATH=/usr/local/bin:/usr/local/libexec:/bin:/usr/bin:/sbin:/usr/sbin")
            for line, prefix in CHECKS:
                console.run("/usr/local/" + line, b"\n" + prefix)
            if args.x11:
                graphics(console, directory, args, http)
            elif args.diagnose:
                diagnose(console)
            if args.hold and guest.poll() is not None:
                if guest.returncode:
                    raise RuntimeError("QEMU stopped with an error")
                return
            if args.system:
                if b"login_tty /dev/ttyv" in console.log or b"getty repeating" in console.log:
                    raise RuntimeError("a text login is competing with the Xorg virtual terminal")
                console.run("sync")
            console.send("/sbin/reboot -pq")
            console.until(b"System halted")
            if guest.wait(timeout=10):
                raise RuntimeError("QEMU exited with an error")
        except Exception:
            print(console.log[-3000:].decode("utf-8", "replace"), file=sys.stderr)
            raise
        finally:
            if args.xfce:
                log = work / "session.log"
                log.write_bytes(bytes(console.log))
                log.replace(directory / ("reopen.log" if args.reopen else "session.log"))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("arch", choices=repository.ABI)
    cpu_option(parser)
    parser.add_argument("--accel", choices=("tcg", "hvf"), default="tcg")
    parser.add_argument("--xfce", action="store_true", help="boot the staged Xfce session and verify its windows")
    parser.add_argument("--x11", action="store_true", help="start Xorg and verify real client pixels")
    parser.add_argument("--diagnose", action="store_true", help="also print unscored Xfce session failures")
    parser.add_argument("--system", action="store_true", help="boot multiuser rc with virtio storage and IPv4")
    parser.add_argument("--http", action="store_true",
                        help="with --system, test Dillo against a temporary HTTP server on host loopback")
    disk_option(parser)
    parser.add_argument("--data-disk", type=Path,
                        help="persistent data disk for interactive --system boots")
    parser.add_argument("--online", action="store_true")
    parser.add_argument("--online-firefox", action="store_true",
                        help="install Firefox, verify packages and restart Xfce after a cold boot")
    parser.add_argument("--firefox", action="store_true",
                        help="with --packages --hold, launch the guest's installed Firefox and a terminal")
    parser.add_argument("--firefox-gui", action="store_true",
                        help="after --online-firefox, check the browser window and local page pixels")
    parser.add_argument("--packages", action="store_true", help="use the Xfce package image and persistent disk")
    parser.add_argument("--apps", action="store_true", help="open Dillo and Xfce Terminal together")
    parser.add_argument("--resize-test", action="store_true",
                        help="verify host-driven resizing with a private QEMU display")
    parser.add_argument("--gpu", choices=("virtio", "ramfb"), default="ramfb")
    parser.add_argument("--hold", action="store_true", help="show X11 until Enter is pressed")
    parser.add_argument("--vnc", type=int, metavar="NUMBER", help="with --hold, use loopback-only VNC")
    parser.add_argument("--kernel", type=Path)
    parser.add_argument("--qemu")
    args = parser.parse_args()
    if args.firefox and (not args.packages or not args.hold):
        parser.error("--firefox requires --packages --hold")
    if args.firefox_gui and (not args.online_firefox or args.apps):
        parser.error("--firefox-gui requires --online-firefox without --apps")
    if args.online_firefox:
        if not args.packages or args.hold or args.http:
            parser.error("--online-firefox requires a disposable --packages desktop without --http")
        args.online = True
    if args.packages:
        args.system = True
    package_disk_defaults(parser, args, PROJECT, args.hold)
    if args.data_disk is None:
        args.data_disk = PROJECT / ".local/data.raw"
    if args.online and not args.packages:
        parser.error("--online requires --packages")
    if args.http and (not args.system or args.hold or args.apps):
        parser.error("--http requires a headless --system boot without --apps")
    if args.vnc is not None and (not args.hold or not 0 <= args.vnc <= 99):
        parser.error("--vnc requires --hold and a display number between 0 and 99")
    if args.system:
        args.xfce = True
    if args.resize_test:
        if args.hold:
            parser.error("--resize-test needs a disposable, headless guest")
        args.gpu = "virtio"
    if args.gpu == "virtio" and (args.arch != "arm64" or not args.xfce):
        parser.error("VirtIO GPU needs the ARM64 Xfce kernel")
    if args.apps and not args.xfce:
        parser.error("--apps requires --xfce or --system")
    if args.hold or args.xfce:
        args.x11 = True
    if args.accel == "hvf" and (args.arch != "arm64" or not args.x11):
        parser.error("HVF needs --x11 on arm64")
    directory = BUILD / "xfce" / repository.ABI[args.arch]
    if directory.resolve() != directory or not directory.is_dir():
        parser.error("run stage.py --image first in a non-symlink build tree")
    expand_package_disk(args)
    with tempfile.TemporaryDirectory(dir=directory) as work:
        args.reopen = False
        smoke(args, directory, Path(work))
        if args.packages and not args.hold:
            for pipe in ("uart.in", "uart.out"):
                (Path(work) / pipe).unlink()
            args.reopen = True
            smoke(args, directory, Path(work))
            subprocess.run([sys.executable, DISK_TOOL,
                            "--check", "--desktop", Path(work) / "smoke.raw"], check=True)


if __name__ == "__main__":
    main()
