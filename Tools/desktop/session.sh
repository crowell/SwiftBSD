# Sourced by FreeBSD sh in the volatile, single-user desktop profile.
export HOME=/tmp XDG_RUNTIME_DIR=/tmp XDG_CONFIG_HOME=/tmp/.config
export XDG_CACHE_HOME=/tmp/.cache XDG_DATA_HOME=/tmp/data
export XDG_DATA_DIRS=/usr/local/share:/usr/share XDG_CONFIG_DIRS=/usr/local/etc/xdg
export XDG_CURRENT_DESKTOP=XFCE XDG_MENU_PREFIX=xfce- GDK_BACKEND=x11
export GSETTINGS_BACKEND=memory NO_AT_BRIDGE=1 GTK_USE_PORTAL=0
export FONTCONFIG_FILE=/tmp/fonts.conf
echo '<fontconfig><dir>/usr/local/share/fonts/dejavu</dir><cachedir>/tmp/fontcache</cachedir></fontconfig>' >"$FONTCONFIG_FILE"
glib-compile-schemas --targetdir=/tmp /usr/local/share/glib-2.0/schemas || return 1
export GSETTINGS_SCHEMA_DIR=/tmp
gdk-pixbuf-query-loaders >/tmp/loaders || return 1
export GDK_PIXBUF_MODULE_FILE=/tmp/loaders

# GLib uses the shared MIME magic and glob tables to select pixbuf loaders.
mkdir -p /tmp/data/mime /tmp/menu /tmp/.config/menus /tmp/.config/xfce4/xfconf/xfce-perchannel-xml
printf 'MIME-Magic\000\n[80:image/png]\n>0=\000\004\211PNG\n[80:image/jpeg]\n>0=\000\003\377\330\377\n[80:image/gif]\n>0=\000\004GIF8\n[80:image/svg+xml]\n>0=\000\004<svg+200\n' >/tmp/data/mime/magic
printf '50:image/png:*.png\n50:image/jpeg:*.jpg\n50:image/svg+xml:*.svg\n50:text/plain:*.txt\n' >/tmp/data/mime/globs2

# Restrict the menu to applications included in this image.
cat >/tmp/.config/menus/xfce-applications.menu <<'MENU'
<Menu>
  <Name>Applications</Name>
  <AppDir>/tmp/menu</AppDir>
  <Include><All/></Include>
</Menu>
MENU
launcher() {
    mkdir -p "/tmp/.config/xfce4/panel/launcher-$1"
    cat >"/tmp/menu/$1.desktop" <<ENTRY
[Desktop Entry]
Type=Application
Name=$2
Exec=$3
Icon=$4
Terminal=false
StartupNotify=false
ENTRY
    cp "/tmp/menu/$1.desktop" "/tmp/.config/xfce4/panel/launcher-$1/$1.desktop"
}
launcher 2 'Text Editor' 'mousepad --disable-server' org.xfce.mousepad
# Thunar is already registered on the session bus. Ask its daemon to
# open the directory without forwarding host file descriptors.
launcher 3 'File Manager' 'gdbus call --session --dest org.xfce.Thunar --object-path /org/xfce/FileManager --method org.xfce.FileManager.DisplayFolder file:///tmp :1 ""' org.xfce.thunar
launcher 4 'Settings' xfce4-settings-manager org.xfce.settings.manager
cat >/tmp/.config/xfce4/xfconf/xfce-perchannel-xml/xfce4-panel.xml <<'PANEL'
<channel name="xfce4-panel" version="1.0">
  <property name="configver" type="int" value="2"/>
  <property name="panels" type="array">
    <value type="int" value="1"/>
    <property name="dark-mode" type="bool" value="true"/>
    <property name="panel-1" type="empty">
      <property name="position" type="string" value="p=6;x=0;y=0"/>
      <property name="length" type="uint" value="100"/>
      <property name="position-locked" type="bool" value="true"/>
      <property name="icon-size" type="uint" value="24"/>
      <property name="size" type="uint" value="36"/>
      <property name="plugin-ids" type="array">
        <value type="int" value="1"/>
        <value type="int" value="2"/>
        <value type="int" value="3"/>
        <value type="int" value="4"/>
        <value type="int" value="5"/>
        <value type="int" value="6"/>
        <value type="int" value="7"/>
        <value type="int" value="8"/>
      </property>
    </property>
  </property>
  <property name="plugins" type="empty">
    <property name="plugin-1" type="string" value="applicationsmenu">
      <property name="button-title" type="string" value="SwiftBSD"/>
      <property name="custom-menu" type="bool" value="true"/>
      <property name="custom-menu-file" type="string" value="/tmp/.config/menus/xfce-applications.menu"/>
    </property>
    <property name="plugin-2" type="string" value="launcher">
      <property name="items" type="array"><value type="string" value="2.desktop"/></property>
    </property>
    <property name="plugin-3" type="string" value="launcher">
      <property name="items" type="array"><value type="string" value="3.desktop"/></property>
    </property>
    <property name="plugin-4" type="string" value="launcher">
      <property name="items" type="array"><value type="string" value="4.desktop"/></property>
    </property>
    <property name="plugin-5" type="string" value="separator"/>
    <property name="plugin-6" type="string" value="tasklist"/>
    <property name="plugin-7" type="string" value="separator">
      <property name="expand" type="bool" value="true"/>
      <property name="style" type="uint" value="0"/>
    </property>
    <property name="plugin-8" type="string" value="clock"/>
  </property>
</channel>
PANEL
export DBUS_SESSION_BUS_ADDRESS=unix:path=/tmp/dbus
cat >/tmp/bus <<'BUS'
<busconfig>
  <type>session</type>
  <listen>unix:path=/tmp/dbus</listen>
  <auth>EXTERNAL</auth>
  <policy context="default">
    <allow send_destination="*"/>
    <allow receive_sender="*"/>
    <allow own="*"/>
    <allow user="root"/>
  </policy>
</busconfig>
BUS
dbus-daemon --config-file=/tmp/bus --nofork --print-address &
# Wait for services to become ready even under slower emulation.
tries=0
while [ ! -S /tmp/dbus ]; do
    tries=$((tries + 1))
    [ "$tries" -lt 100 ] || return 1
    sleep .05
done
/usr/local/lib/xfce4/xfconf/xfconfd &
tries=0
until xfconf-query -l >/dev/null 2>&1; do
    tries=$((tries + 1))
    [ "$tries" -lt 50 ] || return 1
    sleep .1
done
xfconf-query -c xfwm4 -p /general/use_compositing -n -t bool -s false
xfconf-query -c xfce4-desktop -p /desktop-icons/style -n -t int -s 0
xfconf-query -c xfce4-desktop -p /backdrop/screen0/monitordefault/workspace0/last-image -n -t string -s /usr/local/share/backgrounds/xfce/xfce-blue.jpg
xfconf-query -c xfce4-session -p /startup/ssh-agent/enabled -n -t bool -s false
xfce4-session &
