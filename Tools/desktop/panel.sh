# Source in the guest's FreeBSD shell before starting Xfconf.
mkdir -p /tmp/home/.dillo /tmp/home/menu /tmp/home/.config/menus /tmp/home/.config/xfce4/xfconf/xfce-perchannel-xml || return 1

# Dillo loads local documents through its file plug-in on guest loopback.
cat /usr/local/etc/dillo/dpidrc >/tmp/home/.dillo/dpidrc || return 1

# Restrict the menu to applications included in this image.
cat >/tmp/home/.config/menus/xfce-applications.menu <<'MENU'
<Menu>
  <Name>Applications</Name>
  <AppDir>/tmp/home/menu</AppDir>
  <Include><All/></Include>
</Menu>
MENU
launcher() {
    mkdir -p "/tmp/home/.config/xfce4/panel/launcher-$1" || return 1
    cat >"/tmp/home/menu/$1.desktop" <<ENTRY
[Desktop Entry]
Type=Application
Name=$2
Exec=$3
Icon=$4
Terminal=false
StartupNotify=false
ENTRY
    cat "/tmp/home/menu/$1.desktop" >"/tmp/home/.config/xfce4/panel/launcher-$1/$1.desktop"
}
launcher 2 'Text Editor' 'mousepad --disable-server' org.xfce.mousepad || return 1
# Thunar is already registered on the session bus. Ask its daemon to
# open the directory without forwarding host file descriptors.
launcher 3 'File Manager' 'gdbus call --session --dest org.xfce.Thunar --object-path /org/xfce/FileManager --method org.xfce.FileManager.DisplayFolder file:///tmp :1 ""' org.xfce.thunar || return 1
launcher 4 'Settings' xfce4-settings-manager org.xfce.settings.manager || return 1
launcher 9 'Terminal' 'xfce4-terminal --disable-server' org.xfce.terminal || return 1
launcher 10 'Web Browser' 'dillo file:///usr/local/share/swiftbsd/index.html' dillo || return 1
cat >/tmp/home/.config/xfce4/xfconf/xfce-perchannel-xml/xfce4-panel.xml <<'PANEL'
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
        <value type="int" value="9"/>
        <value type="int" value="10"/>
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
      <property name="custom-menu-file" type="string" value="/tmp/home/.config/menus/xfce-applications.menu"/>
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
    <property name="plugin-9" type="string" value="launcher">
      <property name="items" type="array"><value type="string" value="9.desktop"/></property>
    </property>
    <property name="plugin-10" type="string" value="launcher">
      <property name="items" type="array"><value type="string" value="10.desktop"/></property>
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
