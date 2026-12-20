# FreeBSD Xfce on SwiftBSD

## Start Xfce from an installed console

Use a current [installed system](../../Arch/uefi/BSDINSTALL.md) with a
writable root, enough space for the full package set and a graphical
console. The following examples boot an existing UFS disk under QEMU.
Choose the command that matches the guest and adjust the filename.

```sh
python3 -B Tools/distribution/boot_installed.py --arch amd64 --writable --graphics --network SwiftBSD-amd64-ufs.raw
python3 -B Tools/distribution/boot_installed.py --arch arm64 --accel hvf --writable --graphics --network SwiftBSD-arm64-ufs.raw
```

Use `--accel tcg` for a TCG ARM64 install. For an amd64 SATA disk add
`--controller ahci`. The graphical launcher supplies a GOP display and
PS/2 input on amd64, or ramfb and VirtIO keyboard and tablet on ARM64.
Add `--usb utm` to use UTM-style USB input alone on either CPU. The
same option is available in the `installed_startx.py` test below.

Log in as `root` in the guest. This is an experimental system with a
privileged desktop. Use a disposable VM for testing.

```sh
pkg install xorg xfce
startx
```

The `xorg` metapackage brings in `xinit`, which provides `startx`.
The installer supplies [three root dotfiles](native) that select the
packaged scfb, keyboard and mouse drivers on VT 9 and launch the packaged
Xfce session on a private D-Bus. Your packages and home directory stay
on the same root disk. Press **Ctrl+Alt+T** for Xfce Terminal. Choose
**Log Out** from the Xfce menu to return to the shell. On later boots,
just run `startx`.

To test an already provisioned, powered-off image with the default Xfce
keyboard shortcuts, run the following from the repository root.

```sh
python3 -B Tests/installed_startx.py --arch arm64 --accel hvf --fs ufs --repeat --capture desktop.ppm SwiftBSD-arm64-ufs.raw
```

The test boots a temporary QEMU snapshot offline, verifies package
ownership, opens Xfce Terminal with the shortcut, types a command through
the virtual keyboard, captures the screen, logs out and powers down.
The optional `--repeat` checks that a second `startx` works during
the same boot. Add `--terminal-tools` on disks with `tmux` installed to type
into a pane, detach, reattach, then run FreeBSD `truss -f` in the pane
and check both the output and the syscall log. With `--usb utm` the test also opens FreeBSD's `xev` in
Xfce and verifies click coordinates after switching from the USB tablet
to the captured mouse and back. This runs with PS/2 and VirtIO input
disabled.

## Prebuilt desktop profiles

From the repository root on Apple silicon, use the project's Swift toolchain
and a standalone QEMU build with HVF, Cocoa, VirtIO GPU, virtio-rng and QMP.
The package tools need Python 3.9+, curl, OpenSSL and zstd.

```sh
python3 Tools/run.py --system --apps --fetch
```

The ARM64 launcher opens a resizable QEMU window. With `--apps` it opens Dillo on
a local page and Xfce Terminal with FreeBSD `/bin/sh`. The **SwiftBSD**
menu and the five icons beside it launch Text Editor (Mousepad), File
Manager (Thunar), Settings, Terminal and Web Browser. Dillo is a small
graphical HTML browser. Use simple pages that do not require JavaScript.
Omit `--apps` for an empty desktop, or `--system` for an isolated session.
Use `--arch x86_64 --fetch` for the first emulated Intel boot on Apple silicon.
Save files in `/data`, then press Enter in the launching terminal to sync the
disk and shut down.
Closing QEMU directly can lose unsaved work.

| Guest | FreeBSD rc, IPv4 and persistent storage | Single-user, temporary and offline |
| --- | --- | --- |
| ARM64 with Apple HVF | `make xfce-system ACCEL=hvf` | `make xfce ACCEL=hvf` |
| ARM64 under TCG | `make xfce-system` | `make xfce` |
| x86_64 under TCG | `make xfce-system-x86_64` | `make xfce-x86_64` |

Each guest uses one vCPU and 2 GiB of RAM. HVF uses the ARM host CPU
and GICv3. ARM software emulation uses GICv2. No VNC listener is needed.
The UTM framework-only fallback lacks a standalone Cocoa display.

The Swift kernel runs FreeBSD 15.2 `/sbin/init`. The system profile
runs the unmodified rc scripts with this repository's [site configuration](../../Config/rc.conf).
The host launcher logs in as root on the guest serial console. QEMU user
networking has no port forwards. The disk defaults to `.local/data.raw`
and can be changed with `--data-disk PATH` or `DATA_DISK=path`. Only `/data`
persists, with 96 entries and up to 64 KiB per file. Use one VM at a time per disk.

For the 6 GiB [package desktop](../../Docs/Running.md#package-disks),
use `python3 Tools/run.py --packages --apps --fetch`. It has a dedicated
disk per architecture, writable additions to `/usr/local` and a persistent
package database. In Xfce Terminal try `pkg update -f` and
`pkg install -y neovim vim`. The guest connects directly to FreeBSD
quarterly, selects its own mirrors and checks repository signatures.
Select `--local` for the small offline repository. Headless tests use
that repository unless explicitly started with `--online` or `--online-firefox`.

On a disk with Firefox already installed, `python3 Tools/run.py --packages --firefox`
starts Firefox and Terminal. Add `--apps` to open Dillo too.

To test Firefox on a disposable package desktop, run
`python3 Tools/desktop/smoke.py arm64 --accel hvf --packages --online-firefox --firefox-gui`
after building the package kernel and image. On amd64 use `x86_64 --accel tcg`.
The GUI check replaces the panel exercise on the second boot. It verifies the
unique local page title, a viewable Firefox client and rendered page colors
and text inside that window. It then opens the guest desktop page in a new
tab with the virtual keyboard, verifies the title and rendered colors, and
closes that tab to return to the first page. Look for `xfce-firefox.ppm`,
`xfce-firefox-tab.ppm` or
`xfce-firefox-failed.ppm` in `.build/xfce/<ABI>/`. This optional test can
fail even when package installation and the command-line checks pass.

In the Xfce package profile, FreeBSD's `pw` and `pwd_mkdb` can create and
update service accounts. Their database files, `/var/lib`, and new service
directories under `/var/db`, `/var/cache` and `/var/spool` live on the
package disk. The guest accepts only root-owned regular files for account
updates. The private password databases stay restricted to root. Keep the
disk private and use only trusted disk images, since the guest reads this
account information on subsequent boots.

The single-user profile starts a shell directly from init. Both profiles
use the guest shell to start the packaged Xorg server and execute
[the session commands](session.py). The launcher prepares a
temporary home, MIME and font settings, GTK caches and a panel layout.
It starts the private D-Bus session and Xfconf service before launching
`xfce4-session`. Xfce starts its window manager, settings daemon, panel,
Thunar and desktop. Input uses `/dev/sysmouse` and `/dev/ttyv8` (single-user
uses `/dev/ttyv0`). HVF accelerates the CPU. Xorg renders in software with
compositing off.

### Resizing the ARM64 desktop

Interactive ARM64 boots through `Tools/run.py` select `--gpu virtio`. Drag the
window edge and release it. Cocoa waits about one second for resizing to
settle and can constrain the window to its current aspect ratio. Run
`xrandr --current` in Xfce Terminal to see the active size. To request a
different shape, try `xrandr --output Virtual-1 --mode 1280x720`.

The FreeBSD Xorg modesetting driver opens `/dev/dri/card0`. The Swift driver
supports one 2D display, legacy KMS and 32-bit dumb buffers. It bounds the
preferred size to 640×480 through 3840×2160. There is no 3D acceleration.
The launcher listens for DRM hotplug events on `/dev/devctl` in the guest,
reprobes with `xrandr --query` and applies the preferred mode. This image
has devd disabled. The event reader owns the single devctl stream.

For a fixed 1024×768 desktop, pass `--gpu ramfb`. This uses scfb on
`/dev/fb0` and remains the default on amd64 and in headless smoke tests.
The installed and UTM boot paths keep their existing display drivers.

After building a package desktop, run the regression on a disposable disk.

```sh
python3 Tools/desktop/smoke.py arm64 --accel hvf --cpus 4 --packages --apps --resize-test
```

The test sends six host size changes through a private QEMU VNC socket.
It checks QEMU pixels, RandR, the Xfce panel and desktop at every size.
No VNC port is opened.

**Use these images only for experiments.** The session runs as root.
FreeBSD base and packages are read-only. Files saved in `/tmp` are lost
on shutdown. The menu includes a small set of applications. File monitoring
via inotify covers temporary files and directories only. Thumbnail services,
power management, session saving and some settings are unavailable. The
Xfce kernel has partial libthr support. It allows up to 32 processes
without packages and 64 with packages, subject to available memory.
D-Bus and GTK may report missing services or file monitors on the guest serial
console.

### Verify a cold boot

```sh
make smoke-xfce-system ACCEL=hvf
make smoke-xfce-system-x86_64
make smoke-xfce ACCEL=hvf
make smoke-xfce-x86_64
```

The system tests use a temporary disk and restricted QEMU networking.
They check late rc output, the IPv4 address and a disk write.
The default smoke tests check Xorg, the window manager property, actual session
processes and rendered panel and wallpaper pixels. They click the panel, check
the Xfce Terminal child shell and type a command that changes its X11 title.
They open Dillo, verify rendered start-page pixels, follow a local link,
open Mousepad, type through QEMU's keyboard, check the modified document
title and open Thunar and Settings. Interactive boots skip the injected
input. Screenshots go to `.build/xfce/aarch64/xfce.ppm` and
`.build/xfce/aarch64/xfce-input.ppm`. For x86_64, look under
`.build/xfce/amd64/`.

To test guest HTTP without external connectivity, use the following command
after building the system profile. It serves one generated page at a random
host loopback port and uses QEMU guest forwarding under `restrict=on`.
The test checks the request, a random page title and rendered pixels.

```sh
python3 Tools/desktop/smoke.py arm64 --system --accel hvf --http
```

A headless `python3 Tools/run.py --system --smoke --apps` checks both
applications open together. It checks the X11 windows and child shell, waits
for the browser page and terminal pixels to appear, then records the elapsed
time and saves `xfce-desktop.ppm`. The normal
headless test saves `xfce-terminal.ppm` and `xfce-browser.ppm` separately.

The desktop cache uses `desktop-apps-selection.json` and `xfce.img`. Its package
selection is separate from the smaller X11 probe. The tested ARM64 catalogue
provided 157 packages (111.3 MiB compressed) for this selection. To rebuild
from cached, authenticated packages, use

```sh
python3 Tools/desktop/stage.py arm64 --image --xfce --offline
```

## Smaller Xorg tests on ARM64 and x86_64

The graphical probe starts Xorg with the FreeBSD `scfb` driver, connects
`xdpyinfo`, sets a background with `xsetroot` and verifies both eyes of
`xeyes` in the framebuffer.

Use the project's Swift toolchain, Python 3.9+, curl, OpenSSL, zstd and QEMU with ramfb and QMP. The commands below assume the normal project setup. Each `verify` target obtains the corresponding pinned FreeBSD 15.2-RELEASE base archive. Skip it if the archive is already cached.

```sh
make verify .build/x11.elf
python3 Tools/desktop/stage.py arm64 --image
python3 Tools/desktop/smoke.py arm64 --x11

make -f Arch/x86_64/Makefile verify .build/x86_64/X11.img
python3 Tools/desktop/stage.py x86_64 --image
python3 Tools/desktop/smoke.py x86_64 --x11
```

The test injects pointer motion, a left click and the A key through QEMU. It checks that `xev` reports each action and both pupils move. Look for `xeyes.ppm` and `moved.ppm` in `.build/xfce/aarch64/` or `.build/xfce/amd64/`. The test then closes Xorg and powers off.

Use `--hold` to keep the guest open in QEMU's local display until you press Enter in the terminal. The bundled UTM framework has no Cocoa window, so use its VNC backend when needed.

```sh
python3 Tools/desktop/smoke.py arm64 --hold
python3 Tools/desktop/smoke.py x86_64 --hold --vnc 1
```

The second command opens unauthenticated VNC on `127.0.0.1` port 5901, accessible to other users on the same host. QEMU has no network device. X clients use the Unix socket for display `:1`, with TCP explicitly disabled. The single-server guest uses `-nolock`, writes its log and input configuration to `/tmp` and uses `-dumbSched` for single-threaded input.

The stock `mouse` driver reads FreeBSD SysMouse packets from `/dev/sysmouse`. The stock `kbd` driver receives raw scan codes from the virtual console. Its termios setup still reports an unsupported ioctl. The current seat supports a left button and a US keyboard. There is no window manager in this test.

Without `--xfce`, `--x11` or `--hold`, the test runs just the version commands in the ordinary single-user kernel built by `make .build/base.elf` or `make -f Arch/x86_64/Makefile .build/x86_64/Full.img`. This profile has no network device. Both profiles accept `--qemu PATH`, `--kernel PATH` and `--diagnose`. Diagnostics print the actual output and status of `xfce4-session`, `xfwm4` and `xfce4-panel` separately from the required checks. The smaller X11 images omit the desktop-specific configuration and runtime data.

## Package provenance and repeatability

`stage.py` without `--image` fetches only the signed quarterly catalogue and records a plan. With `--image` alone it downloads the probe packages, verifies the release archive again and writes a separate `probe.img` under `.build/xfce/<abi>/`. The regular base images remain untouched. No package scripts run. Package members are copied directly into the guest image without a host installation or extracted package tree.

The tool accepts a single [FreeBSD release key fingerprint](https://cgit.freebsd.org/src/tree/share/keys/pkg/trusted/pkg.freebsd.org.2013102301?h=releng/15.2), checks the RSA signature over the catalogue's hex SHA-256 per [FreeBSD's bootstrap verifier](https://cgit.freebsd.org/src/tree/usr.sbin/pkg/rsa.c?h=releng/15.2), and requires exact sizes and [pkg BLAKE2 checksums](https://github.com/freebsd/pkg/blob/master/libpkg/pkg_checksum.c) from the signed index. A signing key or package format change requires review. Signatures authenticate content without guaranteeing freshness. Quarterly repositories change, and old package URLs may disappear.

Keep the entire cache including `packagesite.pkg`, `selection.json` and the verified packages to replay a build. Every run rechecks the signature and compares the selection with the original lock. Use `--offline` to forbid downloads and `--catalog-sha256` to require a particular signed `packagesite.yaml`. A different snapshot needs a fresh cache directory. For a cache from the earlier 109-package probe, keep the signed catalogue and packages, rename `selection.json` to `no-input-selection.json` and stage again. The additional packages are `xf86-input-keyboard`, `xf86-input-mouse` and `xev`. They must be cached for offline use.

```sh
python3 Tools/desktop/test_stage.py -v
python3 Tools/desktop/stage.py arm64 --offline --image \
    --catalog-sha256 cf4169747790fe2846bcfdbd151a9635aec76c5632743bc168998480c1f486f6
python3 Tools/desktop/stage.py x86_64 --offline --image \
    --catalog-sha256 1254cebeff25e636ff2bc838c5ac0841344b08f07b13b9f85a8ba6462616a21e
```

The two tested catalogues contained 282 packages in the transitive dependency graph for `xfce`, `xorg-server`, `xf86-video-scfb` and `xinit`. Their estimated unpacked sizes were 3546 MiB on arm64 and 3614 MiB on x86_64. The current image must fit under 1 GiB including FreeBSD base. The probe follows declared shared-library dependencies for a smaller set of roots and stages selected executables, libraries, XKB data and configuration from 112 packages per architecture. Downloads were 71.7 and 76.4 MiB respectively, plus the catalogues. Fonts, themes, services and other runtime data needed for a [complete FreeBSD Xfce installation](https://docs.freebsd.org/en/books/handbook/desktop/) are outside this smaller probe subset.
