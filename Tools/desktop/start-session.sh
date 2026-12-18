#!/bin/sh
# Run inside the FreeBSD guest. rc.local starts this from a separate process
# so getty stays available on the serial console if a component fails.
set -e
export PATH=/usr/local/bin:/usr/local/libexec:/bin:/usr/bin:/sbin:/usr/sbin
export LD_LIBRARY_PATH=/usr/local/lib
export USER=root LOGNAME=root SHELL=/bin/sh
export MALLOC_CONF=retain:false,narenas:1,dirty_decay_ms:0,muzzy_decay_ms:0
export PKG_CONFIG_FILE=/packages/online.conf
export DISPLAY=:1 GDK_BACKEND=x11 GSETTINGS_BACKEND=memory NO_AT_BRIDGE=1 GTK_USE_PORTAL=0
export XDG_CURRENT_DESKTOP=XFCE XDG_MENU_PREFIX=xfce-
export XDG_DATA_DIRS=/usr/local/share:/usr/share XDG_CONFIG_DIRS=/usr/local/etc/xdg
export XDG_RUNTIME_DIR=/tmp/run
export HOME=/data/home
export XDG_CONFIG_HOME=$HOME/.config XDG_CACHE_HOME=$HOME/.cache XDG_DATA_HOME=$HOME/.local/share
umask 077
mkdir -p /tmp/home/.config /tmp/run "$XDG_CONFIG_HOME" "$XDG_CACHE_HOME" "$XDG_DATA_HOME"
chmod 700 /tmp/run "$HOME"
. /usr/local/etc/swiftbsd-panel.sh
(
    cd /tmp/home
    for f in .dillo/* .config/menus/* .config/xfce4/panel/*/* .config/xfce4/xfconf/xfce-perchannel-xml/*; do
        test -f "$f" || continue
        test ! -e "$HOME/$f" || continue
        mkdir -p "$HOME/${f%/*}"
        cat "$f" >"$HOME/$f"
    done
)
cd "$HOME"
umask 022
glib-compile-schemas --targetdir=/tmp /usr/local/share/glib-2.0/schemas
export GSETTINGS_SCHEMA_DIR=/tmp
gdk-pixbuf-query-loaders >/tmp/loaders
export GDK_PIXBUF_MODULE_FILE=/tmp/loaders
export DBUS_SESSION_BUS_ADDRESS=unix:path=/tmp/run/bus
dbus-daemon --session --address="$DBUS_SESSION_BUS_ADDRESS" --nofork &
bus=$!
/usr/local/libexec/Xorg :1 -dumbSched -config /usr/local/etc/X11/swiftbsd.conf -nolock -noreset -nolisten tcp -logfile /tmp/Xorg.log &
server=$!
trap 'kill "$server" "$bus" 2>/dev/null || true' EXIT
wait_until() {
    tries=0
    until "$@" >/dev/null 2>&1; do
        kill -0 "$server" "$bus" || return 1
        tries=$((tries+1))
        test "$tries" -lt 90 || return 1
        sleep 1
    done
}
wait_until xdpyinfo
wait_until xfconf-query -l
xfconf-query -c xfwm4 -p /general/use_compositing -n -t bool -s false
xfconf-query -c xfce4-desktop -p /desktop-icons/style -n -t int -s 0
xfconf-query -c xfce4-desktop -p /backdrop/screen0/monitordefault/workspace0/last-image -n -t string -s /usr/local/share/backgrounds/xfce/xfce-blue.jpg
xfconf-query -c xfce4-session -p /startup/ssh-agent/enabled -n -t bool -s false
xfconf-query -c xsettings -p /Net/IconThemeName -t string -s Adwaita
xfce4-session &
manager=$!
wait_until /bin/sh -c 'xprop -root _NET_SUPPORTING_WM_CHECK | grep -q "window id"'
dillo -g 750x550+0+38 file:///usr/local/share/swiftbsd/index.html &
# Leave the terminal in front of the browser.
wait_until /bin/sh -c 'xwininfo -root -tree | grep -q "Dillo:"' || true
xfce4-terminal --disable-server --geometry=60x14+445+405 &
if wait_until /bin/sh -c 'xwininfo -root -tree | grep -q "Xfce4-terminal"'; then
    echo "SwiftBSD desktop ready" >/dev/console
fi
wait "$manager"
sync
