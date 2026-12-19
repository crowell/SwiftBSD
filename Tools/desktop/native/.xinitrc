#!/bin/sh
# Use the packaged Xfce startup script. An Xorg-only install has xterm.
if ! command -v startxfce4 >/dev/null 2>&1; then
    exec xterm
fi

# D-Bus normally creates the machine ID when its system service starts.
# The installed console does not run local services by default.
dbus-uuidgen --ensure || exit 1
if [ -z "$XDG_RUNTIME_DIR" ]; then
    XDG_RUNTIME_DIR=$(mktemp -d /tmp/xdg-runtime.XXXXXXXX) || exit 1
    export XDG_RUNTIME_DIR
fi
export GDK_BACKEND=x11
# Keep GTK helper processes from retaining unused arenas between events.
export MALLOC_CONF="${MALLOC_CONF:-retain:false,narenas:1,dirty_decay_ms:0,muzzy_decay_ms:0}"

# ssh-agent binds a socket under ~/.ssh on FreeBSD 15. SwiftBSD currently
# supports socket nodes in the volatile filesystems only. Set a first-run
# default and leave any explicit session preference alone.
exec dbus-run-session -- /bin/sh -c '
    key=/startup/ssh-agent/enabled
    xfconf-query -c xfce4-session -p "$key" >/dev/null 2>&1 ||
        xfconf-query -c xfce4-session -p "$key" -n -t bool -s false

    # libICE can leave its PID-named socket behind after a clean logout.
    # SwiftBSD reuses PIDs immediately. Only reclaim our own PID, which
    # exec preserves through startxfce4 and xfce4-session.
    ice=/tmp/.ICE-unix
    if [ ! -L "$ice" ] && [ -O "$ice" ] && [ -k "$ice" ] &&
       [ ! -L "$ice/$$" ] && [ -O "$ice/$$" ] && [ -S "$ice/$$" ]; then
        unlink "$ice/$$" || exit 1
    fi
    exec startxfce4
'
