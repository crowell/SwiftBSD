#!/usr/bin/env python3
"""Exercise stock startx on a powered-off native disk after pkg install xorg xfce.

python3 -B Tests/installed_startx.py --arch arm64 --fs ufs --accel hvf --cpus 4 --usb utm disk.raw
python3 -B Tests/installed_startx.py --arch amd64 --fs ufs --controller ahci disk.qcow2

Use a fresh root account with the installer dotfiles and default keyboard
shortcuts. QEMU runs headlessly without networking, in a disposable snapshot.
"""
import argparse
from contextlib import ExitStack
import os
from pathlib import Path
import re
import secrets
import subprocess
import sys
import tempfile
import time

from installed_root import ROOT, boot

sys.path.insert(0, str(ROOT / "Tools/desktop"))
from smoke import Console, Session


def check_packages(c):
    # Opening a large local package database is expensive under TCG.
    packages = c.run("pkg query '%n' xorg xfce xfce4-terminal")
    if not {b"xorg", b"xfce", b"xfce4-terminal"}.issubset(packages.splitlines()):
        raise RuntimeError("The image needs pkg install xorg xfce")
    c.run("pkg which -qo /usr/local/bin/startx", b"x11/xinit")


def scanout(session):
    session.send("screendump", filename=str(session.shot))
    image = session.shot.read_bytes()
    # GOP dimensions vary with firmware.
    fmt, size, high, pixels = image.split(b"\n", 3)
    width, height = map(int, size.split())
    if ((fmt, high, len(pixels)) != (b"P6", b"255", width * height * 3) or
            width < 640 or height < 480):
        raise RuntimeError("Invalid scanout")
    return width, height, pixels


def ready(c, check, label, *, painting=False):
    # TCG can spend several minutes loading the full Xfce package graph.
    deadline = min(c.session.deadline, time.monotonic() + (600 if painting else 240))
    while time.monotonic() < deadline:
        # On a single emulated CPU, polling Xorg during startup competes
        # with the session. Wait for more than the console palette.
        if painting:
            painting = len(set(scanout(c.session)[2][::61])) < 64
            if painting:
                c.until(None, timeout=1)
                c.run('kill -0 "$launcher"', quiet=True)
                continue
        # The window list can change while xwininfo is walking it.
        tree = c.run("xwininfo -root -tree 2>/dev/null || :", quiet=True)
        if check(tree):
            return
        c.run('kill -0 "$launcher"', quiet=True)
        time.sleep(1)
    raise TimeoutError(f"waiting for {label}")


def focused(c, tree, app):
    active = c.run("xprop -root _NET_ACTIVE_WINDOW", quiet=True)
    match = re.search(rb'window id # (0x[0-9a-f]+)', active)
    return match and re.search(rb"\b" + match[1] + rb' .*"' + app + rb'"\)', tree)


def usb_pointers(c):
    session = c.session
    devices = session.send("query-mice")
    if len(devices) != 2 or {d["absolute"] for d in devices} != {True, False}:
        raise RuntimeError(f"Expected USB tablet and mouse, got {devices}")

    def select(absolute):
        device = next(d for d in devices if d["absolute"] == absolute)
        session.send("human-monitor-command", **{"command-line": f"mouse_set {device['index']}"})
        if not any(d["current"] and d["absolute"] == absolute for d in session.send("query-mice")):
            raise RuntimeError(f"Failed to select {device['name']}")

    def pointer(kind, x, y, button):
        events = [dict(type=kind, data=dict(axis="x", value=x)),
                  dict(type=kind, data=dict(axis="y", value=y)),
                  dict(type="btn", data=dict(button="left", down=button))]
        session.send("input-send-event", events=events)
        time.sleep(.12)

    # Run an ordinary FreeBSD X client under the window manager. Return to
    # the same tablet location after relative motion without touching an edge.
    width, height, _ = scanout(session)
    c.run("xev -name SwiftBSDPointer -geometry 490x340+75+65 -event mouse & probe=$!")
    ready(c, lambda tree: b'"SwiftBSDPointer"' in tree, "xev")
    select(True)
    x, y = 290 * 32768 // width, 232 * 32768 // height
    start = len(c.log)
    pointer("abs", x, y, False)
    if not c.until(b"MotionNotify event", start, timeout=12):
        raise RuntimeError("Missing USB tablet motion in Xorg")
    # The final move exceeds one SysMouse packet. A button transition
    # in the same tablet report must happen at the final position.
    for absolute, target in ((True, 290), (False, 322), (True, 290), (True, 160), (True, 456)):
        select(absolute)
        start = len(c.log)
        for down in (True, False):
            if absolute:
                pointer("abs", target * 32768 // width, y, down)
            else:
                pointer("rel", 32 if down else 0, 0, down)
        if not c.until(b"ButtonRelease event", start, timeout=12):
            raise RuntimeError("Missing button release in Xorg")
        if not c.until(b"same_screen", c.log.index(b"ButtonRelease event", start), timeout=5):
            raise RuntimeError("Incomplete xev event")
        events = c.log[start:]
        for event in (b"ButtonPress", b"ButtonRelease"):
            match = re.search(event + rb" event.*?root:\((\d+),(\d+)\)", events, re.S)
            if not match or abs(int(match[1]) - target) > 2 or abs(int(match[2]) - 232) > 2:
                raise RuntimeError(f"Incorrect {event!r} at x={target}: {events!r}")
    c.run('kill "$probe"')
    print("PASS Xorg USB tablet, captured mouse and tablet resynchronization", flush=True)

    # Use the stock panel launch path, including the extra fork for
    # libgtop_server2. Select the penultimate item so different package
    # categories and font sizes do not shift the target.
    for down in (False, True, False):
        pointer("abs", 40 * 32768 // width, 13 * 32768 // height, down)
    ready(c, lambda tree: re.search(rb'"Xfce4-panel"\)\s+\d{3,}x\d{3,}\+', tree),
          "Applications menu")
    for key in ("end", "up", "ret"):
        session.send("send-key", keys=[dict(type="qcode", data=key)], **{"hold-time": 100})
        time.sleep(.25)

    # A deadlock during startup already creates a 10x10 hidden window.
    # Require the focused dialog and a successful helper handshake.
    def about(tree):
        return (re.search(rb'"Xfce4-about"\)\s+\d{3,}x\d{3,}\+', tree) and
                focused(c, tree, b"Xfce4-about"))

    ready(c, about, "About Xfce dialog")
    session.send("send-key", keys=[dict(type="qcode", data=k) for k in ("alt", "f4")],
                 **{"hold-time": 120})
    ready(c, lambda tree: b'"Xfce4-about"' not in tree and b'"Xfce4-panel"' in tree,
          "About Xfce exit")
    print("PASS Applications menu, About Xfce and dialog close", flush=True)


def terminal_tools(c):
    """Drive the actual Xfce Terminal and verify the pane from the UART."""
    session = c.session
    tag = secrets.token_hex(6)
    output = f"/tmp/trace-{tag}"
    c.run("command -v tmux && command -v truss")
    c.run("test -z \"$(pgrep -x tmux)\"")

    def expect(line):
        # Allow time for TCG to start both the tmux daemon and a shell.
        c.run(f"for i in $(jot 30); do {line} && break; sleep 1; done; {line}", quiet=True)

    def attached(value):
        expect(f'test "$(tmux display-message -p \'#{{session_attached}}\' 2>/dev/null)" = {value}')

    session.type("tmux\r")
    # Wait for the graphical client to create the socket before
    # connecting an observer from the serial console.
    expect("test -S /tmp/tmux-0/default")
    attached(1)
    session.type(f"echo {tag}\r")
    # Check shell output on its own line. An echo from the outer terminal
    # or a line containing the command text must not satisfy this check.
    expect(f"tmux capture-pane -p | grep -qx {tag}")
    session.send("send-key", keys=[dict(type="qcode", data=k) for k in ("ctrl", "b")],
                 **{"hold-time": 100})
    time.sleep(0.3)
    session.key("d")
    attached(0)
    session.type("tmux attach\r")
    attached(1)
    c.run(f"tmux capture-pane -p | grep -qx {tag}")
    session.type(f"truss -f -o {output} /bin/echo traced-{tag}\r")
    expect(f"tmux capture-pane -p | grep -qx traced-{tag}")
    expect(f"grep -q 'write.*traced-{tag}' {output} && grep -q 'process exit, rval = 0' {output}")
    session.type("exit\r")
    expect("! tmux has-session 2>/dev/null")
    print("PASS tmux pane I/O, detach, reattach and truss from Xfce Terminal", flush=True)


def exercise(c, fs, capture, repeat, pointers, cpus=1, *, tools=False):
    session = c.session
    c.until(b"login: ")
    if f" on / ({fs}, read/write)".encode() not in c.log or b"SwiftBSD |" not in c.log:
        raise RuntimeError("Missing native read/write root")
    if cpus > 1:
        for label in ("SMP online", "SMP user CPUs"):
            if f"{label}={cpus:#x}".encode() not in c.log.splitlines():
                raise RuntimeError(f"Expected {cpus} CPUs at {label}")
        print(f"PASS {cpus} CPUs online for user threads", flush=True)
    c.send("root")
    c.until(b"root@swiftbsd:~ # ")
    c.run("test -c /dev/ttyv8 && test -c /dev/sysmouse && test -c /dev/fb0")
    pages = c.run("sysctl -n hw.availpages")
    count = re.search(rb"(?m)^([0-9]+)$", pages)
    if not count:
        raise RuntimeError("Missing guest memory size")
    print(f"Guest frame pool: {int(count[1]) // 256} MiB", flush=True)
    check_packages(c)
    if repeat:
        launch(c, None)
    launch(c, capture, pointers, tools=tools)
    c.send("sync && /sbin/reboot -pq")
    c.until(b"System halted")
    if session.guest.wait(timeout=30):
        raise RuntimeError("Poweroff failed")
    print("PASS shutdown")


def launch(c, capture, pointers=False, *, tools=False):
    session = c.session
    # Leave a UART shell for independent observations. X and the session
    # see precisely the arguments and environment of a normal login.
    started = time.monotonic()
    c.run('startx >/tmp/startx.log 2>&1 & launcher=$!')
    c.run("export DISPLAY=:0")

    def desktop(tree):
        return (re.search(rb'"Xfce4-panel"\)\s+\d{3,}x\d{2,}\+', tree) and
                re.search(rb'"Xfdesktop"\)\s+\d{3,}x\d{3,}\+', tree) and
                all(role in tree for role in (b'"Xfwm4"', b'"Xfce4-session"', b'"Xfsettingsd"', b'"Thunar"')) and
                b"window id" in c.run("xprop -root _NET_SUPPORTING_WM_CHECK", quiet=True))

    ready(c, desktop, "Xfce desktop", painting=True)
    print(f"PASS stock Xfce desktop after {time.monotonic() - started:.2f}s", flush=True)
    if pointers:
        usb_pointers(c)
    # Use Xfce's standard shortcut. The terminal must inherit the session
    # bus, own focus and have spawned its shell before we type.
    session.send("send-key", keys=[dict(type="qcode", data=k) for k in ("ctrl", "alt", "t")],
                 **{"hold-time": 120})

    def terminal(tree):
        if not focused(c, tree, b"Xfce4-terminal"):
            return False
        processes = c.run("ps -axo pid,ppid,comm", quiet=True)
        owner = re.search(rb"(?m)^ *([0-9]+) +[0-9]+ +xfce4-terminal *$", processes)
        return owner and re.search(rb"(?m)^ *[0-9]+ +" + owner[1] + rb" +sh *$", processes)

    ready(c, terminal, "Xfce Terminal")
    path = "/tmp/xkey-" + secrets.token_hex(6)
    session.type("uname -a\r")
    session.type(f"touch {path}\r")
    c.run(f"for i in 1 2 3 4 5; do test -f {path} && break; sleep 1; done; test -f {path}")
    width, height, pixels = scanout(session)
    if len(set(pixels)) < 64:
        raise RuntimeError("Expected a rendered Xfce desktop")
    if capture:
        with capture.open("xb") as shot:
            shot.write(session.shot.read_bytes())
    print(f"PASS Xfce Terminal, keyboard and {width}x{height} scanout", flush=True)
    if tools:
        terminal_tools(c)
    session.type("xfce4-session-logout --logout --fast\r")
    c.run('wait "$launcher" && test ! -S /tmp/.X11-unix/X0 && test ! -e /tmp/.X0-lock')
    c.run("unset DISPLAY")
    print("PASS Xfce logout", flush=True)


def test(args):
    disk = boot.source(args.image)
    boot.standalone(disk, boot.image_format(disk))
    if args.capture and (args.capture.exists() or args.capture.is_symlink()):
        raise ValueError(f"Refusing to overwrite existing capture {args.capture}")
    qemu, fw, accel = boot.runtime(args.arch, firmware=os.getenv("QEMU_FIRMWARE"), accel=args.accel)
    command = boot.boot_command(args.arch, qemu, fw, disk, accel, writable=True, graphics=True,
                                controller=args.controller, usb=args.usb, cpus=args.cpus)
    with ExitStack() as stack:
        work = Path(stack.enter_context(tempfile.TemporaryDirectory()))

        def fifo(path):
            os.mkfifo(path, 0o600)
            fd = os.open(path, os.O_RDWR | os.O_NONBLOCK)
            stack.callback(os.close, fd)
            return fd

        reader, sender = fifo(work / "uart.out"), fifo(work / "uart.in")
        command[command.index("-serial") + 1] = "pipe:" + str(work / "uart")
        command.extend(["-qmp", "stdio", "-snapshot"])
        start = time.monotonic()
        guest = stack.enter_context(subprocess.Popen(command, stdin=subprocess.PIPE, stdout=subprocess.PIPE))
        stack.callback(guest.kill)
        session = Session(guest, work, work / "console.log")
        if accel == "tcg":
            session.deadline = start + (1800 if args.repeat else 1000)
        c = Console(session, reader, sender, start)
        try:
            exercise(c, args.fs, args.capture, args.repeat, args.usb, args.cpus,
                     tools=getattr(args, 'terminal_tools', False))
        except (RuntimeError, TimeoutError, OSError):
            print(c.log[-4000:].decode("utf-8", "replace"), file=sys.stderr)
            # A failed X client can leave a runnable shell even if the
            # guest cannot fork tail(1). Collect its log with builtins.
            if guest.poll() is None and b"startx >/tmp/startx.log" in c.log:
                start = len(c.log)
                try:
                    c.send('while IFS= read -r line; do echo "$line"; done </tmp/startx.log; echo LOG-"END"')
                    c.until(b"\nLOG-END\n", start, timeout=4)
                except (RuntimeError, OSError, TimeoutError):
                    pass
                print(c.log[max(start, len(c.log) - 5000):].decode("utf-8", "replace"), file=sys.stderr)
            raise


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--arch", choices=("arm64", "amd64"), required=True)
    parser.add_argument("--fs", choices=("ufs", "zfs"), required=True)
    parser.add_argument("--accel", choices=("hvf", "tcg"))
    parser.add_argument("--controller", choices=("virtio", "ahci", "nvme"), default="virtio")
    parser.add_argument("--usb", choices=("utm", "xhci"), help="exercise USB and launch About Xfce from Applications")
    parser.add_argument("--repeat", action="store_true", help="log out and run startx a second time")
    parser.add_argument("--terminal-tools", action="store_true", help="exercise installed tmux and truss")
    parser.add_argument("--capture", type=Path, help="save a new PPM screenshot of Xfce Terminal")
    parser.add_argument("image", type=Path)
    boot.add_cpu_argument(parser)
    test(parser.parse_args())
