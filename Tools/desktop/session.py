"""Start the stock FreeBSD Xfce session from the QEMU serial console."""
import re
import time

XORG_CONFIG = """Section "ServerFlags"
Option "AutoAddDevices" "false"
Option "InputThread" "false"
EndSection
Section "InputDevice"
Identifier "Mouse0"
Driver "mouse"
Option "Protocol" "SysMouse"
Option "Device" "/dev/sysmouse"
Option "AccelerationProfile" "-1"
Option "CorePointer"
EndSection
Section "InputDevice"
Identifier "Keyboard0"
Driver "kbd"
Option "CoreKeyboard"
Option "XkbLayout" "us"
EndSection
"""


KMS_CONFIG = XORG_CONFIG + """Section "Device"
Identifier "VirtIO"
Driver "modesetting"
Option "kmsdev" "/dev/dri/card0"
Option "AccelMethod" "none"
Option "SWcursor" "true"
Option "ShadowFB" "true"
Option "PageFlip" "false"
EndSection
"""


def prepare(c, *, persistent=False):
    # Recreate the panel's transient menu and runtime directory on every
    # boot. Only package guests have a data disk sized for a desktop home.
    c.run("mkdir -p /tmp/home/.config /tmp/home/.cache /tmp/run && chmod 700 /tmp/run")
    c.send("export HOME=/tmp/home XDG_RUNTIME_DIR=/tmp/run XDG_CONFIG_HOME=/tmp/home/.config")
    c.send("export XDG_CACHE_HOME=/tmp/home/.cache XDG_DATA_HOME=/tmp/home/.local/share")
    c.send("export XDG_DATA_DIRS=/usr/local/share:/usr/share XDG_CONFIG_DIRS=/usr/local/etc/xdg")
    c.send("export DISPLAY=:1 GDK_BACKEND=x11 GSETTINGS_BACKEND=memory NO_AT_BRIDGE=1 GTK_USE_PORTAL=0")
    c.send("export XDG_CURRENT_DESKTOP=XFCE XDG_MENU_PREFIX=xfce-")
    c.run(". /usr/local/etc/swiftbsd-panel.sh")
    if persistent:
        # Seed only missing files from this boot's panel and Dillo defaults.
        # Keep XDG_RUNTIME_DIR in /tmp so stale sockets cannot survive reboot.
        c.run("mkdir -p /data/home/.config /data/home/.cache /data/home/.local/share && chmod 700 /data/home")
        c.run("(cd /tmp/home && for f in .dillo/* .config/menus/* .config/xfce4/panel/*/* "
              ".config/xfce4/xfconf/xfce-perchannel-xml/*; do "
              'test -f "$f" || continue; test ! -e "/data/home/$f" || continue; '
              'mkdir -p "/data/home/${f%/*}" && cat "$f" >"/data/home/$f" || exit 1; done)')
        c.send("export HOME=/data/home XDG_CONFIG_HOME=/data/home/.config")
        c.send("export XDG_CACHE_HOME=/data/home/.cache XDG_DATA_HOME=/data/home/.local/share")
    c.run("dbus-uuidgen --get")
    c.run("glib-compile-schemas --targetdir=/tmp /usr/local/share/glib-2.0/schemas")
    c.send("export GSETTINGS_SCHEMA_DIR=/tmp")
    c.run("gdk-pixbuf-query-loaders >/tmp/loaders")
    c.send("export GDK_PIXBUF_MODULE_FILE=/tmp/loaders")
    c.run("fc-match Sans", b"DejaVu")
    c.run("gsettings get org.gnome.desktop.interface font-name")
    c.send("export DBUS_SESSION_BUS_ADDRESS=unix:path=/tmp/run/bus")
    c.send("dbus-daemon --session --address=$DBUS_SESSION_BUS_ADDRESS --nofork --print-address &")
    c.until(b"unix:path=/tmp/run/bus,guid=")
    c.run("dbus-send --session --dest=org.freedesktop.DBus --print-reply / org.freedesktop.DBus.ListNames",
          b'string "org.freedesktop.DBus"')


def visible(tree, width=1024, height=768):
    return (re.search(rb'"Xfce4-panel"\)\s+%dx[1-9][0-9]+\+' % width, tree) and
            re.search(rb'"Xfdesktop"\)\s+%dx%d\+' % (width, height), tree) and
            all(name in tree for name in (b'"Xfwm4"', b'"Xfce4-session"', b'"Xfsettingsd"', b'"Thunar"')))


def windows(c, directory, check, label):
    end = min(c.session.deadline, time.monotonic() + (150 if label == "session" else 85))
    initial = True
    while time.monotonic() < end:
        if not initial or label != "session":
            time.sleep(0.7)
        initial = False
        start = len(c.log)
        try:
            tree = c.run("xwininfo -root -tree", quiet=True)
        except RuntimeError:
            # Panel tooltips can disappear between QueryTree and GetGeometry.
            # Retry this transient X11 race only, discarding the partial tree.
            output = c.log[start:]
            if b"\nresult=1\n" in output and (b"X Error: 3: Window" in output or
                                              b"X Error: 9: Drawable" in output):
                continue
            raise
        if check(tree):
            return tree
    c.session.capture()
    c.session.shot.replace(directory / "xfce-failed.ppm")
    c.run("ps -axo pid,ppid,comm", diagnostic=True)
    raise RuntimeError(f"missing Xfce windows for {label}")


def follow_display(c):
    # FreeBSD drm-kmod reports hotplug through devctl. This image has no
    # devd running. Block on records instead of continually spawning xrandr.
    # A mode set alone can use Xorg's cached preferred mode. Reprobe the
    # outputs first, especially when the host asks for a new custom size.
    c.run("sysctl hw.bus.devctl_queue=1")
    c.send("cat /dev/devctl | while read -r event; do case \"$event\" in "
           "'!system=DRM subsystem=CONNECTOR type=HOTPLUG cdev=dri/card0'*) "
           "xrandr --query >/dev/null && xrandr --output Virtual-1 --preferred || echo 'RandR resize failed' ;; esac; done &")


def launch(c, directory, *, kms=False):
    # Let D-Bus activate Xfconf via its packaged service descriptor.
    c.run("xfconf-query -l", b"xfce4-session")
    for setting in (
        "xfwm4 -p /general/use_compositing -n -t bool -s false",
        "xfce4-desktop -p /desktop-icons/style -n -t int -s 0",
        "xfce4-desktop -p /backdrop/screen0/monitor%s/workspace0/last-image "
        % ("Virtual-1" if kms else "default") +
        "-n -t string -s /usr/local/share/backgrounds/xfce/xfce-blue.jpg",
        "xfce4-session -p /startup/ssh-agent/enabled -n -t bool -s false",
        "xsettings -p /Net/IconThemeName -t string -s Adwaita",
    ):
        c.run("xfconf-query -c " + setting)
    # Only start the session manager. Its packaged X11 failsafe profile
    # must start the window manager, panel, settings, desktop and Thunar.
    started = time.monotonic()
    c.send("xfce4-session &")
    # Repeatedly running xwininfo during startup walks every window and
    # competes with Xorg on the same virtual CPU. Sample QEMU scan-out
    # until the wallpaper and panel are present, then verify the clients.
    # Window creation precedes painting, especially under software emulation.
    # Check both the panel and desktop to rule out a black scan-out with a cursor.
    until = min(c.session.deadline, time.monotonic() + 175)
    while time.monotonic() < until:
        width, height, frame = c.session.frame()
        def pixel(x, y):
            start = (width * y + x) * 3
            return frame[start:start + 3]
        if (len(set(frame[:24 * width * 3])) > 24 and max(pixel(width * 2 // 3, 12)) < 120 and
                all(pixel(x, y)[2] > pixel(x, y)[0] + 35
                    for x in (width // 7, width * 5 // 6) for y in (height // 4, height * 3 // 4))):
            break
        # Drain UART while waiting, without forking any guest processes.
        c.until(None, timeout=0.35)
    else:
        c.session.shot.replace(directory / "unpainted.ppm")
        raise RuntimeError("the mapped Xfce windows did not paint the framebuffer")
    windows(c, directory, lambda tree: visible(tree, width, height), "session")
    c.run("xprop -root _NET_SUPPORTING_WM_CHECK", b"_NET_SUPPORTING_WM_CHECK(WINDOW): window id")
    # Confirm identities and parentage, independent of window names.
    processes = c.run("ps -axo pid,ppid,comm")
    rows = re.findall(rb"(?m)^ *([0-9]+) +([0-9]+) +(\S+) *$", processes)
    managers = {pid for pid, _, name in rows if name == b"xfce4-session"}
    clients = {name for _, parent, name in rows if parent in managers}
    required = {b"xfwm4", b"xfsettingsd", b"xfce4-panel", b"xfdesktop", b"Thunar"}
    if len(managers) != 1 or required - clients:
        raise RuntimeError(f"missing Xfce session processes: {required - clients!r}")
    now = time.monotonic()
    print(f"Xfce visible after {now - c.started:.2f} s from QEMU launch, "
          f"{now - started:.2f} s from xfce4-session", flush=True)
    shot = directory / "xfce.ppm"
    c.session.shot.replace(shot)
    print("PASS Xfce session, window manager, settings, panel, Thunar and desktop", shot, flush=True)


def wait_for_focus(c, window):
    for _ in range(25):
        active = c.run("xprop -root _NET_ACTIVE_WINDOW", quiet=True)
        if re.search(rb"window id # " + window + rb"\b", active):
            return
        time.sleep(0.2)
    raise RuntimeError(f"guest window {window!r} did not receive focus")


def terminal(c, directory, open_app):
    session = c.session
    title = b'"Terminal": ("xfce4-terminal" "Xfce4-terminal")'
    tree = open_app(212, title)
    window = re.search(rb'(0x[0-9a-f]+) ' + re.escape(title), tree).group(1)
    wait_for_focus(c, window)
    # Check VTE spawned a shell before injecting any input into the guest.
    for _ in range(30):
        processes = c.run("ps -axo pid,ppid,comm", quiet=True)
        owner = re.search(rb"(?m)^ *([0-9]+) +[0-9]+ +xfce4-terminal *$", processes)
        if owner and re.search(rb"(?m)^ *[0-9]+ +" + owner.group(1) + rb" +sh *$", processes):
            break
        time.sleep(0.3)
    else:
        raise RuntimeError("No /bin/sh process attached to Xfce Terminal")
    session.pointer(600, 400, False)
    session.type("uname -m\r")
    # Issue OSC 2 through the *graphical* shell. Only a working keyboard,
    # PTY, child process and terminal emulator can update its X title.
    keys = {"'": "apostrophe", "\\": "backslash", "]": "bracket_right",
            ";": "semicolon", " ": "spc", "-": "minus"}
    for ch in r"printf '\033]2;swiftbsd-pty\007'":
        session.key(keys.get(ch, ch))
    session.key("ret")
    windows(c, directory, lambda t: window + b' "Terminal - swiftbsd-pty"' in t, "terminal PTY")
    session.capture()
    session.shot.replace(directory / "xfce-terminal.ppm")
    session.type("exit\r")
    windows(c, directory, lambda t: b'"Xfce4-terminal")' not in t, "terminal shutdown")
    print("PASS Xfce Terminal shell, PTY input and dynamic title", flush=True)


def local_server(stack):
    # The optional HTTP test serves one generated page, never host files.
    from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
    import secrets
    import threading

    token = secrets.token_hex(8)

    class Page(BaseHTTPRequestHandler):
        def do_GET(self):
            if self.path != "/" + token:
                self.send_error(404)
                return
            body = (f"<!doctype html><html><head><title>SwiftBSD HTTP {token}</title></head>"
                    '<body style="background:#194563;color:white;margin:50px">'
                    "<h1>Dillo on SwiftBSD</h1><p>Response from the local test server.</p>"
                    "</body></html>").encode("ascii")
            self.send_response(200)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            self.server.received.set()

        def log_message(self, *args):
            pass

    server = stack.enter_context(ThreadingHTTPServer(("127.0.0.1", 0), Page))
    server.received = threading.Event()
    server.token = token
    threading.Thread(target=server.serve_forever, daemon=True).start()
    stack.callback(server.shutdown)
    return server


def launch_firefox(c, directory, *, terminal_open):
    if not terminal_open:
        c.send("xfce4-terminal --disable-server --geometry=60x14+445+405 &")
        windows(c, directory, lambda tree: b'"Xfce4-terminal")' in tree, "Xfce Terminal")
    # This mode never installs packages or replaces an existing profile.
    installed = c.run("if test -x /usr/local/bin/firefox; then echo browser-installed; fi", quiet=True)
    if b"\nbrowser-installed\n" not in installed:
        print("Firefox is missing on this disk. In Xfce Terminal run pkg install firefox, "
              "then restart the guest.", flush=True)
        return
    c.send("firefox /usr/local/share/swiftbsd/index.html &")
    print("Starting the installed Firefox with the guest's desktop page.", flush=True)


def firefox_window(tree, title):
    # Use the client's absolute screen position after Xfwm reparents it.
    # Firefox also creates an unmapped 10x10 startup window.
    match = re.search(rb'(?im)^[ \t]*(0x[0-9a-f]+) "' + re.escape(title) +
                      rb'[^"\n]*": \("[^"\n]*" "firefox"\)[ \t]+'
                      rb'(\d+)x(\d+)[+-]\d+[+-]\d+[ \t]+([+-]\d+)([+-]\d+)', tree)
    if match:
        w, h, x, y = map(int, match.groups()[1:])
        left, top = max(0, x), max(0, y)
        right, bottom = min(1024, x + w), min(768, y + h)
        if right - left >= 360 and bottom - top >= 240:
            return match[1].decode("ascii"), (left, top, right, bottom)


def firefox_painted(frame, bounds):
    # Require the page's gold stripe, dark field and white glyphs on the
    # field, all within the visible portion of the matching Firefox client.
    left, top, right, bottom = bounds
    stripe = field = text = 0
    for y in range(top, bottom):
        row = frame[3 * (1024 * y + left):3 * (1024 * y + right)]
        if row.count(b"\xff\xad\x56") >= 250:
            stripe += 1
        if row.count(b"\x18\x45\x63") >= 160:
            field += 1
            if row.count(b"\xff\xff\xff") >= 12:
                text += 1
    return stripe >= 8 and field >= 80 and text >= 12


def check_firefox(c, directory, *, keyboard=False):
    import secrets

    token = secrets.token_hex(6)
    title = f"SwiftBSD {token}"
    html = (f"<!doctype html><title>{title}</title>"
            '<body style="margin:0;background:#184563;color:white;border-top:20px solid #ffad56;'
            'font:24px sans-serif;padding:24px">'
            f"<b>Firefox on SwiftBSD</b><p>Local page {token}</p>")
    profile = f"/data/firefox-{token}"
    c.run(f"mkdir -m 700 {profile} && printf '%s' '{html}' >/tmp/firefox.html")
    command = (f"firefox --no-remote -profile {profile} file:///tmp/firefox.html "
               ">/data/firefox-run.log 2>&1")
    if keyboard:
        c.run(f"echo 'echo $$ >/tmp/browser-pid; exec {command}' >/tmp/start-browser", quiet=True)
        c.session.type("sh /tmp/start-browser\r")
        c.run('i=0; while ! test -s /tmp/browser-pid && test $i -lt 20; '
              'do i=$((i+1)); sleep 1; done; browser=$(cat /tmp/browser-pid)')
    else:
        c.send(f"{command} & browser=$!")
    started = time.monotonic()
    end = min(c.session.deadline - 10, started + 420)
    failure = "Firefox did not show the local page"
    while time.monotonic() < end:
        c.until(None, timeout=2)
        alive = c.run('kill -0 "$browser" 2>/dev/null || echo firefox-exited', quiet=True)
        if b"\nfirefox-exited\n" in alive:
            failure = "Firefox exited before painting the local page"
            break
        # Avoid repeated X clients and pipes while Firefox is starting.
        # Confirm client identity and recapture inside its actual geometry.
        if not firefox_painted(c.session.capture(), (0, 0, 1024, 768)):
            continue
        tree = c.run("xwininfo -root -tree || :", quiet=True)
        found = firefox_window(tree, title.encode("ascii"))
        if not found:
            continue
        window, bounds = found
        info = c.run(f"xwininfo -id {window} 2>/dev/null || :", quiet=True)
        if b"Map State: IsViewable" in info and firefox_painted(c.session.capture(), bounds):
            shot = directory / "xfce-firefox.ppm"
            c.session.shot.replace(shot)
            print(f"PASS Firefox displayed {title} after {time.monotonic() - started:.2f} s", shot, flush=True)
            check_firefox_tab(c, directory, window, title.encode("ascii"))
            return
    c.session.capture()
    c.session.shot.replace(directory / "xfce-firefox-failed.ppm")
    c.run("tail -c 2048 /data/firefox-run.log", diagnostic=True)
    raise RuntimeError(failure)


def check_firefox_tab(c, directory, window, title):
    session = c.session
    wait_for_focus(c, window.encode("ascii"))

    def chord(a, b):
        session.send("send-key", **{"keys": [dict(type="qcode", data=k) for k in (a, b)],
                                    "hold-time": 70})
        c.until(None, timeout=0.4)

    def painted(expected, local):
        end = min(session.deadline - 10, time.monotonic() + 100)
        while time.monotonic() < end:
            c.until(None, timeout=1)
            if b"\nfirefox-exited\n" in c.run('kill -0 "$browser" 2>/dev/null || echo firefox-exited', quiet=True):
                break
            frame = session.capture()
            if local:
                if frame.count(b"\x14\x47\x63") < 20000 or frame.count(b"\xf1\xf6\xfa") < 50000:
                    continue
            elif not firefox_painted(frame, (0, 0, 1024, 768)):
                continue
            client = firefox_window(c.run("xwininfo -root -tree || :", quiet=True), expected)
            if client and client[0] == window:
                return
        session.capture()
        session.shot.replace(directory / "xfce-firefox-failed.ppm")
        c.run("tail -c 2048 /data/firefox-run.log", diagnostic=True)
        raise RuntimeError(f"Firefox did not display {expected!r} in the original window")

    # Use the guest keyboard to open a second tab. Closing it must reveal
    # the original page and title, not a fresh process or replacement tab.
    chord("ctrl", "t")
    c.until(None, timeout=1.6)
    chord("ctrl", "l")
    session.type("file")
    chord("shift", "semicolon")
    session.type("///usr/local/share/swiftbsd/index.html\r")
    painted(b"SwiftBSD Desktop", True)
    session.shot.replace(directory / "xfce-firefox-tab.ppm")
    chord("ctrl", "w")
    painted(title, False)
    print("PASS Firefox opened the guest desktop page in a new tab and returned to the first tab", flush=True)


def check_http(c, directory, server):
    c.send(f"dillo http://10.0.2.100:8080/{server.token} &")
    title = b'"Dillo: SwiftBSD HTTP ' + server.token.encode("ascii") + b'"'
    windows(c, directory, lambda tree: server.received.is_set() and title in tree, "HTTP response")
    for _ in range(60):
        if c.session.capture().count(bytes.fromhex("194563")) > 100000:
            c.session.shot.replace(directory / "xfce-http.ppm")
            print("PASS Dillo HTTP request, unique window title and response pixels", flush=True)
            return
        time.sleep(0.2)
    raise RuntimeError("Dillo received HTTP content but did not paint it")


def browser(c, directory, open_app):
    session = c.session
    open_app(250, b'"Dillo: SwiftBSD Desktop": ("dillo" "Dillo")')
    # Verify the local page's blue heading and pale content area in ramfb.
    for _ in range(60):
        frame = session.capture()
        if frame.count(b"\x14\x47\x63") > 40000 and frame.count(b"\xf1\xf6\xfa") > 150000:
            break
        time.sleep(0.2)
    else:
        raise RuntimeError("Dillo did not paint the local start page")
    session.shot.replace(directory / "xfce-browser.ppm")
    # Follow only the in-guest About link, then close the browser and its
    # file service to free process slots for the other tests.
    session.pointer(120, 490, False)
    time.sleep(0.3)
    session.click(120, 490)
    windows(c, directory, lambda t: b'"Dillo: About Dillo"' in t, "browser navigation")
    session.send("send-key", **{"keys": [dict(type="qcode", data=k) for k in ("ctrl", "q")],
                                "hold-time": 50})
    windows(c, directory, lambda t: b'("dillo" "Dillo")' not in t, "browser shutdown")
    c.run("dpidc stop")
    print("PASS Dillo launch, rendered local page and link navigation", flush=True)


def exercise(c, directory):
    # Only the virtual keyboard and pointing device can activate these
    # launchers. Check the window manager's titles for the resulting changes.
    session = c.session
    def open_app(x, title):
        session.pointer(x, 16, False)
        time.sleep(0.35)
        session.click(x, 16)
        return windows(c, directory, lambda tree: title in tree, title)

    terminal(c, directory, open_app)
    browser(c, directory, open_app)

    tree = open_app(114, b'"Untitled 1 - Mousepad"')
    editor = re.search(rb'(0x[0-9a-f]+) "Untitled 1 - Mousepad"', tree).group(1)
    # Xwininfo can see the 640x480 client before Xfwm reparents or focuses
    # it. Wait for the editor surface before clicking into the document.
    session.pointer(600, 450, False)
    for _ in range(80):
        frame = session.capture()
        if all(frame[i:i + 60] == b"\xff" * 60 for i in
               (3 * (1024 * y + 320) for y in (200, 300, 400))):
            break
        time.sleep(0.2)
    else:
        raise RuntimeError("Mousepad did not paint its document")
    session.click(600, 450)
    wait_for_focus(c, editor)
    session.type("swiftbsd")
    windows(c, directory, lambda tree: b'"*Untitled 1 - Mousepad"' in tree, "modified document")
    session.capture()
    session.shot.replace(directory / "xfce-input.ppm")
    print("PASS Xfce panel click and keyboard input in Mousepad", flush=True)
    open_app(148, b'"tmp - Thunar"')
    open_app(185, b'"Settings": ("xfce4-settings-manager"')
    time.sleep(1)
    session.capture()
    session.shot.replace(directory / "xfce-apps.ppm")
    print("PASS Thunar and Settings launched from the Xfce panel", flush=True)


def apps_painted(frame):
    # Dillo's heading and page background remain visible behind VTE. A
    # black rectangle can precede GTK's first redraw under emulation.
    # Check for light glyphs on black in the first text row as well.
    if (frame.count(b"\x14\x47\x63") <= 40000 or
            frame.count(b"\xf1\xf6\xfa") <= 100000 or
            frame.count(b"\0\0\0") <= 100000):
        return False
    line = b"".join(frame[(y * 1024 + 405) * 3:(y * 1024 + 610) * 3] for y in range(460, 479))
    # A solid white block cursor can be present before the shell has
    # written anything. The antialiased prompt adds intermediate shades.
    return line.count(b"\0\0\0") > 2000 and len(set(line)) > 12


def open_desktop_apps(c, directory, interactive=False, *, running=False):
    # Standalone boot media launch both clients inside rc.local.
    home = b'"Dillo: SwiftBSD Desktop": ("dillo" "Dillo")'
    if not running:
        c.send("dillo -g 750x550+0+38 file:///usr/local/share/swiftbsd/index.html &")
        windows(c, directory, lambda tree: home in tree, "Dillo start page")
        c.send("xfce4-terminal --disable-server --geometry=60x14+445+405 &")
    windows(c, directory, lambda tree: home in tree and b'"Xfce4-terminal")' in tree,
            "Dillo and Xfce Terminal together")
    for _ in range(40):
        rows = c.run("ps -axo pid,ppid,comm", quiet=True)
        parent = re.search(rb"(?m)^ *([0-9]+) +[0-9]+ +xfce4-terminal *$", rows)
        if parent and re.search(rb"(?m)^ *[0-9]+ +" + parent.group(1) + rb" +sh *$", rows):
            break
        time.sleep(0.25)
    else:
        raise RuntimeError("Xfce Terminal did not start its shell")
    # A mapped X11 window and a running child can precede its first paint
    # by several seconds on TCG. Drain the console between QEMU captures.
    until = min(c.session.deadline, time.monotonic() + 30)
    while time.monotonic() < until:
        width, height, frame = c.session.frame()
        if interactive and (width, height) != (1024, 768):
            print(f"Dillo and Xfce Terminal opened at {width}x{height}", flush=True)
            return
        if apps_painted(frame):
            c.session.shot.replace(directory / "xfce-desktop.ppm")
            print("PASS Dillo and Xfce Terminal with /bin/sh open together "
                  f"after {time.monotonic() - c.started:.2f} s from QEMU launch", flush=True)
            return
        c.until(None, timeout=0.2)
    if interactive:
        # The user can move, cover or close windows while we are checking.
        print("Applications started. Could not verify both windows in the current view.", flush=True)
        return
    c.session.shot.replace(directory / "xfce-failed.ppm")
    raise RuntimeError("Dillo and Xfce Terminal did not paint together")
