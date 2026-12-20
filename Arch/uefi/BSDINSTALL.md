# Install SwiftBSD with FreeBSD 15.2 bsdinstall

The normal installation boots to a **text login**. You can install
[Xorg and Xfce on that same root](#start-xfce-in-the-same-amd64-utm-machine).
A separate prebuilt Xfce profile is also available. Both use the
FreeBSD installer and disk formats on amd64 and arm64. The interactive USB and optical
installers target amd64 UEFI. Use the image builder below for either architecture.

**Use a spare machine or VM with a disposable destination disk.** The
installer erases the selected whole disk. Physical Intel hardware has yet
to be validated. Keep any disks containing valuable data disconnected.
The initial console account is root with an empty password. The text launcher defaults to offline and read-only. The desktop launcher
enables outbound IPv4 and writes to the installed VM disk by default.

## What works after installation

FreeBSD GENERIC runs the installer. Its stock `bsdinstall script` creates
a GPT, EFI system partition and either UFS2 or a single-disk ZFS pool,
then extracts the matching `base.txz` and the SwiftBSD EFI program.
The installed system runs the Swift kernel. Its FreeBSD userland runs
`/sbin/init`, `/etc/rc`, getty, PAM, login and a shell.

After UEFI exits, SwiftBSD can attach the same disk through virtio-blk
or the EFI-selected AHCI or NVMe controller on amd64. It checks the
virtio serial or hardware device path, both GPT copies and the root
identity recorded during firmware boot. A mismatch disables writes. Use the
launchers below to supply the expected disk and network configuration.
A read-only boot uses the cached base and cannot verify persistence.

## Install the native Xfce desktop

From the checkout, with the [desktop build prerequisites](../../README.md)
installed, run one of the following sequences. Use an unused output path.
The build uses a matching Xfce image and FreeBSD 15.2 release set. The
installer provisions a sparse disk of about 20 GiB. The desktop VM needs
7 GiB RAM for ARM64 or 6 GiB for amd64.

### ARM64 on Apple silicon

```sh
make -f Arch/uefi/desktop.mk desktop-arm64 ACCEL=hvf
python3 -B Tools/distribution/bsdinstall.py --arch arm64 --accel hvf --fs ufs \
  --desktop --test --fetch --app .build/natdesk/arm64-hvf/BOOTAA64.EFI \
  --output SwiftBSD-arm64-ufs.raw
python3 -B Tools/distribution/desktop_boot.py --arch arm64 --accel hvf SwiftBSD-arm64-ufs.raw
```

### AMD64 under QEMU

```sh
make -f Arch/uefi/desktop.mk desktop-amd64
python3 -B Tools/distribution/bsdinstall.py --arch amd64 --fs zfs \
  --desktop --test --fetch --app .build/natdesk/amd64/BOOTX64.EFI \
  --output SwiftBSD-amd64-zfs.raw
python3 -B Tools/distribution/desktop_boot.py --arch amd64 SwiftBSD-amd64-zfs.raw
```

Either architecture accepts `--fs ufs` or `--fs zfs`. For software-emulated
ARM64 use `ACCEL=tcg`, `.build/natdesk/arm64/BOOTAA64.EFI` and
`--accel tcg`. The default interactive desktop has no forwarded ports.
Pass `--offline` to restrict networking. The guest runs as root.

Use Xfce Terminal to exercise both persistent filesystems.

```sh
mount
df -h / /data
echo hello > /root/my-file
pkg install -y jq
jq --version
sync
/sbin/reboot -pq
```

Open the same launcher again. Check `cat /root/my-file` and `pkg info jq`.
New desktop images have two partitions, an ESP and a UFS2 or ZFS root.
The home directory `/data/home`, pkg database `/data/pkgdb`, package
cache `/data/cache`, and newly installed files under `/usr/local` live on
the same filesystem as `/root`. The writeback cache flushes at sync and
shutdown. The installer puts the firmware's original desktop files under
`/boot/swiftbsd-local`. The kernel presents those files under `/usr/local`
until a package publishes a replacement. Unlinking the replacement reveals
the original at that name. The kernel keeps shell and account overrides in a protected
`/data/.swiftbsd` directory. Temporary mounts such as `/tmp` are volatile.
Older p3 images retain their original layout. Back up files before any
reinstall. Pass `--disk-gib 32` to bsdinstall.py for a 32 GiB sparse disk.
Use the matching desktop kernel from the same checkout as the installer.

To verify the desktop with a private overlay, append `--test --fs ufs`
or `--test --fs zfs` to the matching desktop launch command. Use
`--test-online` in place of `--test` for the FreeBSD quarterly mirror.
This runs two boots and checks a file written by Xfce Terminal, the package
database and jq. A successful install of one package cannot establish
compatibility with every dependency, daemon or post-install script.

To distribute a standalone desktop with local Mac launchers, run

```sh
python3 -B Tools/distribution/native_bundle.py --arm64-ufs SwiftBSD-arm64-ufs.raw \
  --amd64-zfs SwiftBSD-amd64-zfs.raw --output SwiftBSD-Xfce
```

The bundle supports any subset of the four architecture and filesystem
combinations. Supply HVF images for ARM64. The tool compresses fresh raw
disks, checks and compares the qcow2 copies and writes SHA256SUMS.
For local use, pass `--uncompressed` to keep sparse qcow2 images with
faster random reads. They use more space on the host.
Verify those hashes before the first writable boot.

## Try an installed text login

Use Python 3 and QEMU with the corresponding EDK2 firmware installed.
The launcher also runs by itself next to the supplied standalone qcow2
images. On Apple silicon use the HVF build.

```sh
python3 boot_installed.py --writable --network --arch arm64 --accel hvf SwiftBSD-arm64-hvf-ufs.qcow2
python3 boot_installed.py --writable --network --arch amd64 SwiftBSD-amd64-zfs.qcow2
```

Select just one command. Match the ARM build to the accelerator. Use
`--accel tcg` for the ARM64 TCG images. By default the launcher looks for
`edk2-*.fd` in QEMU's share/qemu directory. Pass `--firmware DIR` to
override it. Log in as `root`. Try these commands in the guest.

```sh
uname -srm
cat /etc/hostname
ps -axo pid,ppid,comm
mount
/sbin/reboot -pq
```

The hostname file should contain `swiftbsd-native`. With the launcher,
press Control-A then x to leave QEMU. The boot console identifies UFS2
or ZFS. Check for `/dev/vtbd0p2 on / (ufs, ...)` or `zroot/ROOT/default on /
(zfs, ...)`. If the root is `base on / (swiftbsd, ...)`, the kernel is
using its read-only fallback. The amd64 console installer at `51b3d85`
supports [upgrading a copy](#upgrade-a-copy-of-an-amd64-console). Older
layouts may require a fresh install.

## Build a disk from the checkout

Use the [SwiftBSD development toolchain](../../README.md) and a QEMU
system emulator for the guest. Run the commands from the repository
root. Use a new output filename each time. The scripts check the pinned
FreeBSD release hashes. `--fetch` downloads missing installer media.
Each run creates a new sparse disk file in a private directory. For
Xorg and Xfce add `--disk-gib 32` and choose UFS. The 4 GiB default is
intended for console tests.
`--test --login` requires a writable root in an offline QEMU snapshot
before publishing the disk. A read-only fallback fails this check. Keep
the disk disposable and rebuild from a fresh output path if the pool
does not have a usable log head.

```sh
make -f Arch/uefi/Makefile native-efi NATIVE_LOGIN=1
python3 -B Tools/distribution/bsdinstall.py --arch amd64 --fs ufs \
  --app .build/uefi/NativeLogin/EFI/BOOT/BOOTX64.EFI \
  --fetch --test --login --output SwiftBSD-amd64-ufs.raw
python3 -B Tools/distribution/boot_installed.py --writable --network --arch amd64 SwiftBSD-amd64-ufs.raw
```

For ARM64 on Apple silicon use the hardware-accelerated build.

```sh
make -f Arch/uefi/Makefile native-arm64-efi NATIVE_LOGIN=1 ACCEL=hvf
python3 -B Tools/distribution/bsdinstall.py --arch arm64 --fs zfs --accel hvf \
  --app .build/uefi/NativeLoginARM64-hvf/EFI/BOOT/BOOTAA64.EFI \
  --fetch --test --login --output SwiftBSD-arm64-hvf-zfs.raw
python3 -B Tools/distribution/boot_installed.py --writable --network --arch arm64 --accel hvf SwiftBSD-arm64-hvf-zfs.raw
```

Both architectures accept `--fs ufs` or `--fs zfs`. For ARM64 software
emulation use `ACCEL=tcg`, `--accel tcg` and the application under
`.build/uefi/NativeLoginARM64/`. ARM64 requires QEMU virt, a device tree,
PL011, the ARM generic timer and a random source. These tests use GICv3
for HVF, GICv2 for TCG and a VirtIO random device.

## Run the installed ARM64 system in UTM with HVF

On Apple silicon, build a normal ARM64 HVF login disk with enough space
for Xorg and Xfce. Skip the first two commands if you already have a
current, fully shut-down ARM64 HVF NativeLogin UFS disk.

```sh
make -f Arch/uefi/Makefile native-arm64-efi NATIVE_LOGIN=1 ACCEL=hvf
python3 -B Tools/distribution/bsdinstall.py --arch arm64 --accel hvf --fs ufs --disk-gib 32 \
  --app .build/uefi/NativeLoginARM64-hvf/EFI/BOOT/BOOTAA64.EFI \
  --fetch --test --login --output SwiftBSD-arm64-hvf-ufs.raw
python3 -B Tools/distribution/utm.py arm64 SwiftBSD-HVF.utm \
  --installed SwiftBSD-arm64-hvf-ufs.raw --network
```

The last command copies a standalone raw or qcow2 disk into a **new** UTM
bundle. It checks image integrity and preserves the kernel and packages
already on the disk. Select a matching ARM64 HVF install yourself. The
tool does not detect the installed CPU or convert an amd64 guest. Allow
space for a temporary copy and the new VM. The original stays unchanged.

Open `SwiftBSD-HVF.utm` in UTM and press Play. Leave the CD drive empty.
The QEMU backend uses Apple Hypervisor, four virtual CPUs, 4.5 GiB of RAM,
a VirtIO disk, USB input and a graphical console. The optional `--network`
uses outbound QEMU NAT without forwarded ports. The UTM Network pane
stays empty. Do not add a second adapter.

Log in as `root` (empty password on a fresh install). For a new disk run
`pkg install xorg xfce xfce4-terminal dillo` once. Then run `startx`.
Use **Control+Option+T** for Xfce Terminal and run `dillo` for the browser.
Log out of Xfce to return to the console. Run `sync && /sbin/reboot -pq`
to power off. The root filesystem and package database persist inside
the bundle. Use this root desktop only for testing.

## Build an interactive Intel USB installer

Use the amd64 EFI application above. The builder starts a temporary
FreeBSD VM to expand the release mini-memstick, add verified packages and
connect the Install menu item to SwiftBSD. The helper uses the host's
architecture by default. Both QEMU system emulators are needed on Apple
silicon when testing Intel media. No physical disk is passed to this VM.

```sh
python3 -B Tools/distribution/interactive.py \
  --app .build/uefi/NativeLogin/EFI/BOOT/BOOTX64.EFI \
  --fetch --test --login --output SwiftBSD-amd64-memstick.img
```

The test boots the USB image as a virtual disk, checks refused choices,
installs both filesystems on disposable targets and boots each target
alone. Adding `--test-pc` exercises a USB mass-storage source on xHCI
with SATA and NVMe destinations.

## Install from the amd64 ISO in UTM

Open the preconfigured **`Installer/SwiftBSD-Install.utm`** in the
Intel download and select `SwiftBSD-amd64-bsdinstall.iso` in its CD
drive. If you only have the ISO, [create the matching UTM machine](#build-the-iso-and-a-blank-utm-machine)
with `--network`. This sets up emulated x86-64, UEFI, a VGA console,
USB input, outbound NAT and a blank 32 GiB sparse virtual disk.
The ISO installs the operating system. UTM chooses the network hardware.
A new VM created in UTM’s wizard can have a different adapter.

1. Check that just one CD drive is attached. The installer expects `cd0`.
2. Boot the machine, select **Install** and check the empty virtual disk
   size and model. The USB and optical menus use the same prompts.
   Enter the virtual disk name, then `ufs` or `zfs` and the exact
   confirmation printed on screen.
3. Shut down after installation completes. Eject the ISO in UTM and
   start the same machine again. Log in as `root`.

### If the installed VM stops at the console check

Current amd64 installers support UTM's direct USB keyboard, tablet
and mouse on Q35 with **Force PS/2 controller** off. Leave USB enabled.
Either **VGA** or **virtio-vga** supplies a GOP display. On UTM firmware
starting at 800×600 the loader prefers 1024×768 so Xorg can map the
entire display in whole pages. If no aligned mode is available the
keyboard can still drive the text console. The tablet and captured mouse
share one pointer position in Xorg. USB sharing is unnecessary for
these built-in input devices.

If an older loader stops at a message asking for PS/2 or COM1, power
off, enable **Edit → QEMU → Tweaks → Force PS/2 controller** and start
the same disk with the ISO ejected. Upgrade the installed system before
disabling that fallback. For a serial console, use COM1 at `0x3f8`.

The USB input drivers target UTM's QEMU ICH9 EHCI on Q35 and emulated
xHCI on virt or Q35. The installed login kernel also supports experimental
removable storage on direct xHCI ports.

### Test a disposable USB disk

Use a **scratch image**. Physical controllers and forwarded host drives
have no test coverage. This code runs in the installed Swift kernel.
The installer itself runs FreeBSD GENERIC.

A supported disk appears as `/dev/da0` with primary MBR slices such as
`/dev/da0s1`. Additional disks get separate unit numbers. Check the
names in `/dev` before mounting. For a small compatible FAT32 test image
with a file named `readme.txt`, run as root

```sh
ls /dev/da*
mount -t msdosfs /dev/da0s1 /mnt
cat /mnt/readme.txt
cp /mnt/readme.txt /mnt/copy.txt
fsync /mnt/copy.txt
umount /mnt
```

Use 512-byte sectors, USB high or SuperSpeed Bulk-Only Transport and a
flat FAT32 root that fits in one cluster. Both allocation tables must
agree. Files must have contiguous allocation, short alphanumeric names
with optional hyphens or underscores, and at most 64 KiB each. A long-name
record is accepted only when it changes the casing of an 8.3 name.
The driver checks the root and the allocation tables on mount, and
keeps the file data in the bounded temporary inode pool. A write needs
enough contiguous free space for the new contents before the old chain
can be released. Unmount before unplugging. If interrupted during a write,
check the image with FreeBSD before using it again.

This version lacks directories below the root, unlink, rename, general
long names, GPT slices, hubs, UAS, EHCI storage and secondary UFS or
exFAT mounts. It does not enable USB boot.

The [QEMU test](../../Tests/usb_storage.py) uses a private copy of an
installed UFS login disk. It boots with a keyboard, tablet, mouse and a
USB disk, then connects a second disk after login. The raw test removes
the second device during a read. With `--fat`, GENERIC creates the
volume and checks the contents again after the SwiftBSD guest shuts down.

```sh
python3 Tests/usb_storage.py --arch arm64 --accel hvf --log /tmp/usb.log /path/to/arm64.raw
python3 Tests/usb_storage.py --arch arm64 --accel hvf --log /tmp/fat.log --fat /path/to/arm64.raw
```

For amd64 use `--arch amd64 --accel tcg` with the amd64 installation.
The FAT32 test needs the cached FreeBSD release image for that architecture.

### Networking for the amd64 console

The `1b0c174` installed console requests IPv4, netmask, router and DNS
from DHCP at boot. It prefers VirtIO (`vtnet0`) and can use one emulated
82540EM E1000 (`em0`) on amd64. Lease renewal is still missing. Both
adapters passed QEMU networking tests on a custom subnet. The E1000
also passed a signed FreeBSD package bootstrap, catalogue update and
installation of `tree` with QEMU user networking. UTM's macOS Shared
Network backend remains unverified. The older `b891927` installer
needs VirtIO with the default QEMU user network.

If `pkg update` reports `Non-recoverable resolver failure` after a
manual UTM install, check the network adapter. For an existing VM with
the default **E1000** adapter and **Shared Network**, you can switch to
VirtIO with QEMU user networking without reinstalling.

Save your work and run `sync && /sbin/reboot -pq` in the guest. Wait for a
complete shutdown. A suspended VM must be resumed and shut down first.
Close the UTM settings window. In Terminal on your Mac, run this from
the SwiftBSD checkout, replacing `SwiftBSD` with the VM’s exact name.

```sh
osascript Tools/distribution/utm_network.applescript "SwiftBSD"
```

The helper uses UTM 5.0.9 in Applications. It requires one stopped
x86-64 QEMU VM with that name, one default Shared E1000 adapter, no port
forwards and no additional QEMU arguments. It keeps the MAC address and
disk and sets up outbound NAT without port forwarding. Start the VM in
UTM after it confirms the change.

For manual setup, shut down the VM. Remove its default E1000 adapter
and add these two entries in **QEMU → Arguments**. Remove `-nic none` if
present. Keep the other settings and the installed disk.

```text
-netdev user,id=swiftbsd
-device virtio-net-pci,disable-modern=on,addr=0x06,netdev=swiftbsd
```

This configuration uses QEMU's `10.0.2.0/24` network and PCI slot 6.
The UTM Network panel will look empty because QEMU arguments configure
the device. After boot, check for `IPv4 online` and run these commands
inside the guest.

```sh
ping -c 1 10.0.2.2
getent hosts pkg.freebsd.org
fetch -T 15 -o /dev/null https://pkg.freebsd.org/
```

To test a separate copy, shut down the source VM completely, then use
`python3 -B Tools/distribution/utm.py amd64 Copy.utm --recover "Virtual Machine.utm" --network`.
This requires a single standalone disk and creates new EFI variables.
The original VM stays untouched.

### Start Xfce in the same amd64 UTM machine

Use a current installation on a writable UFS disk, with at least 12 GiB
of virtual disk space (32 GiB recommended), 3584 MiB RAM and outbound
networking. The full Xorg dependency set is too large for the current
ZFS write log. For an existing console installed from older media,
upgrade it first using the instructions below. Keep your UTM machine
and its existing files and packages.

Log in as root. The guest is a privileged test environment. Run

```sh
pkg install xorg xfce
startx
```

Wait for installation to complete successfully before running `startx`.
FreeBSD's `xorg` package brings in `xinit`, the X server and drivers.
The installer supplies missing `/root/.xinitrc`, `/root/.xserverrc` and
`/root/.xorg.conf`. Existing files are preserved. Xfce uses a session
D-Bus, FreeBSD scfb and the kernel's graphics VT and system mouse.
**Ctrl+Alt+T** opens Xfce Terminal. **Log Out** returns to the shell.
Subsequent logins only require `startx`. All packages, home files and
configuration live on the same root. The desktop is software rendered
and Intel guests on Apple silicon use CPU emulation. Large installations
and session startup may take several minutes.

See [QEMU launch and test commands](../../Tools/desktop/README.md#start-xfce-from-an-installed-console)
for both architectures.

### Legacy prebuilt desktop conversion

This older helper selects a separate preloaded desktop at boot. Skip
this section for a normal `pkg install xorg xfce` installation.

Use UTM 5.0.9, Python 3, QEMU, a local filesystem with atomic directory
exchange, and a trusted `b891927`, `1b0c174` or `d79541c` console with one standalone
qcow2 disk and a `SwiftBSD_RW` UFS label. Keep a backup. The source of
the desktop kernel and files must be the unmodified `bdd3514` amd64 UFS
desktop from the original release bundle. This flow rejects ZFS, saved
states and snapshots. It needs space for temporary copies of the disks.

1. In the guest, save your work and run `sync && /sbin/reboot -pq`. Wait
   for it to power off and quit UTM completely with **Command-Q**.
2. In the SwiftBSD checkout on your Mac, adjust the two paths below.
   The first command verifies the release files and runs an offline
   stock FreeBSD helper to check UFS and add the desktop to a copy.
   `--fetch` allows downloading missing, checksum-pinned FreeBSD media.

```sh
vm="$HOME/Library/Containers/com.utmapp.UTM/Data/Documents/SwiftBSD.utm"
seed="$HOME/Downloads/SwiftBSD-Xfce-bdd3514/SwiftBSD-amd64-ufs.qcow2"
python3 -B Tools/distribution/utm_desktop.py "$vm" --seed "$seed" --fetch
```

3. When the helper finishes, open the original `SwiftBSD.utm` path and
   press **Play**. The desktop profile uses 6 GiB RAM, one emulated
   CPU, ramfb, PS/2 and VirtIO with outbound NAT. It starts Xfce as
   root with Terminal and Dillo. No guest launch command is needed.

Keep the adjacent `SwiftBSD.utm.swiftbsd` folder. It contains the other
system's disk, firmware and settings. The two copies keep separate
changes from this point on. The desktop uses `/data/home` and a separate
package database seeded from the console's local records. Any installed
service accounts are copied into the desktop's protected account store.
It runs the older desktop kernel, so console fixes do not automatically
carry over. If you also use the console updater, restore the paired
console before rolling back the update. Resume the updated console
before selecting its desktop again.

For **either** operation below, first shut down the active guest and
quit UTM. Run just the command you need with the same `vm` path.

```sh
# Return to the original console.
python3 -B Tools/distribution/utm_desktop.py "$vm" --restore
# Select the previously prepared desktop again.
python3 -B Tools/distribution/utm_desktop.py "$vm" --resume-desktop
```

The offline checks cover the desktop boot manifest and round trips
between profiles on a disposable bundle. Starting the converted desktop
inside UTM still needs a live test.

### Upgrade the console in an existing UTM machine

For a trusted amd64 UFS console on macOS, you can keep the same UTM
machine, firmware, network and drive settings. Back up the VM first.
Use one standalone qcow2 disk with no snapshots and no paired desktop
profile. Save your work in the guest, run `sync && /sbin/reboot -pq`,
wait for power-off and quit UTM completely with **Command-Q**.

With QEMU and Python 3 installed, run this in the SwiftBSD checkout.
Use the matching console EFI and manifest from your new build.

```sh
vm="$HOME/Library/Containers/com.utmapp.UTM/Data/Documents/SwiftBSD.utm"
python3 -B Tools/distribution/utm_upgrade.py "$vm" --fetch \
  --app BOOTX64.EFI --manifest native-login.bin --min-disk-gib 12 --backup-tag startx1
```

The helper checks UFS with FreeBSD, replaces the loader on a private
copy and verifies a writable console login in an offline QEMU snapshot.
It exchanges the original and updated disks in one filesystem operation.
Open the same machine in UTM and press **Play**. Keep the adjacent
`SwiftBSD.utm.console-upgrade-startx1` directory. It holds the rollback
copy. Small UFS disks grow to 12 GiB on the staged copy. Only the active
disk receives new writes. The same kernel boots to a shell and can run
`startx` after the packages are installed.

To change versions, shut down the guest and quit UTM again, then run
one of these commands with the same VM path.

```sh
# Select the original disk.
python3 -B Tools/distribution/utm_upgrade.py "$vm" --backup-tag startx1 --restore
# Return to the upgraded disk.
python3 -B Tools/distribution/utm_upgrade.py "$vm" --backup-tag startx1 --resume
```

Both upgrade tools recognize the original `51b3d85`, `b891927`,
`1b0c174`, `d79541c`, `c05cfe6` and `e5a79dc` console loaders. For a different
trusted previous build, provide its EFI file with `--previous-app`. For another upgrade or to
keep a separate UTM machine, use the copy workflow below.

### Upgrade a copy of an amd64 console

Changing the network adapter restores DNS and HTTPS on the original
`51b3d85` image. Its kernel can still fail while bootstrapping `pkg`,
extracting the archive, or loading a repository catalogue. Those fixes
are in the installed kernel. Booting the original disk again will still
use its old `/boot/loader.efi`.

In the running guest, use `mount` to identify the root filesystem. Save
your files and run `sync && /sbin/reboot -pq`. Wait for a complete
power-off. Keep the original as a backup. Use a stopped, trusted UTM
bundle with one internal disk, or a standalone `.qcow2` or `.raw` image.
A suspended guest is unsuitable.

From the SwiftBSD checkout on macOS, use the development toolchain,
QEMU and UTM. Supply the path to your original VM, choose new output
names and substitute `--fs ufs` for a UFS2 installation.

```sh
make -f Arch/uefi/Makefile native-efi NATIVE_LOGIN=1
python3 -B Tools/distribution/upgrade_console.py --fs zfs --fetch \
  "Virtual Machine.utm" --output Updated.qcow2
python3 -B Tools/distribution/utm.py amd64 Updated.utm \
  --recover Updated.qcow2 --network
```

The helper runs FreeBSD 15.2 against a private copy, verifies the old
loader, replaces it and checks the filesystem. It requires a successful
SwiftBSD login, writable root and shutdown in a snapshot before publishing
the disk. Open `Updated.utm` in UTM without an ISO. The new machine uses
its own disk and EFI variables. The original VM stays unchanged.

To use a supplied matching build, skip `make` and pass
`--app BOOTX64.EFI --manifest native-login.bin` to `upgrade_console.py`.
Keep that EFI file. After the first upgrade, pass the previous version
as `--previous-app` alongside the new one. The tool requires the original
login manifest and console login settings.

### Install packages on a networked console

Check for `IPv4 online` and a writable UFS or ZFS root. As root, run the
following in the guest. Skip the bootstrap step if `pkg -N` already
reports installed packages.

```sh
pkg bootstrap -y
pkg update
pkg install -y tree
/usr/local/bin/tree --version
```

The guest uses FreeBSD's HTTPS repositories and signing keys. The console
installer and upgrade helper set `PKG_RWHICH_DATABASE: no` in
`/usr/local/etc/pkg.conf` only when the file is absent. The optional
reverse file index for `pkg rwhich` can exceed pkg's extraction budget in
`/tmp`. The setting keeps the full ports catalogue, package searches and
signature checks enabled. If a previous configuration enables that index
and reports `repository archive entry is too large: files`, try
`pkg -o PKG_RWHICH_DATABASE=no update -f` for one refresh.

The initial catalogue import can take several minutes in software
emulation. Check for signature or fork errors even if the command exits
successfully.
Use `df -h /` to check available space. On ZFS, large updates also
consume space in the [intent log](#persistence-tests-and-limits).

To repeat the online check from the host, use a fresh, powered-off
login disk. The test boots with outbound networking and discards all
guest writes. Use `--bootstrap` for a shorter check.

```sh
python3 -B Tests/installed_packages.py --arch amd64 SwiftBSD-amd64-ufs.raw
python3 -B Tests/installed_packages.py --arch arm64 --accel hvf SwiftBSD-arm64-hvf-zfs.raw
```

### D-Bus fails while creating the messagebus group

Older console kernels can report `pw: gr_mkdb(): Read-only file system`
on a writable root. They allow creation of the temporary group file
but reject its rename over the fixed boot copy of `/etc/group`.
Upgrade the console kernel to `d79541c` or later using the steps above.
After the next boot, retry the failed package and verify the account.

```sh
pkg install dbus
id messagebus
pkg info dbus
```

The FreeBSD package creates UID and GID 556. Resume your previous
`pkg install` command after this check. Existing installed dependencies
are kept. The quarterly `xfce` package does not pull in `xinit`, which
provides `startx`, or `xorg-server`. Include `xorg` in your install command.
For a graphical session follow
[the UTM desktop steps](#start-xfce-in-the-same-amd64-utm-machine).

The console supports the atomic file replacements used by FreeBSD
`pw` and `pwd_mkdb`. The five visible files in `/etc` retain the
installer's fixed-size EFI boot copies on disk. New versions live in
the protected `/etc/.swiftbsd-pw` directory on the same UFS or ZFS
root. Preserve that directory for offline backups. A stock FreeBSD
kernel mounting the volume sees the original files directly. Arbitrary
overwrites of the boot files are still disabled.

On a fresh disposable console, run the following from the checkout.
The account test compares against stock FreeBSD on an overlay.
The package test builds an offline repository from signed quarterly
metadata and verified archives. It runs the real pre-install script,
checks installed packages and repeats the checks on a cold boot.
Use `--stock` for a separate FreeBSD GENERIC comparison.

```sh
python3 -B Tests/installed_accounts.py --arch amd64 --reference ufs --fetch SwiftBSD-amd64-ufs.raw
python3 -B Tests/installed_dbus.py --arch amd64 --fs ufs --controller ahci --fetch SwiftBSD-amd64-ufs.raw
python3 -B Tests/installed_dbus.py --arch arm64 --accel hvf --fs zfs --fetch SwiftBSD-arm64-hvf-zfs.raw
```

### Build the ISO and a blank UTM machine

To build the ISO from the trusted memstick image above and generate
an empty machine on macOS with UTM installed, run the following.

```sh
python3 -B Tools/distribution/interactive_iso.py \
  --image SwiftBSD-amd64-memstick.img --output SwiftBSD-amd64-bsdinstall.iso \
  --fetch --test --login
python3 -B Tools/distribution/utm.py amd64 SwiftBSD-Install.utm --bsdinstall --network
```

If you already have the ISO, run only the last command. Omit `--network`
to create an offline VM.

The ISO builder uses FreeBSD makefs and an EFI El Torito boot image.
It checks the volume label, boot catalog and SHA-256. Use the ISO as
optical media and the memstick image for a USB drive.

## Install on an Intel test machine

1. Check the [Intel CPU, memory and console requirements](README.md#physical-intel-machines).
   Use x64 UEFI that permits unsigned applications, NX, RDRAND and four-level
   paging. Use at least 4 GiB RAM on a PC. The current build needs free RAM
   from 256 MiB through 1792 MiB exclusive.
   For local input use a PS/2 keyboard and a compatible GOP display.
   A firmware USB keyboard can stop working when firmware services end.
   An on-board 16550 COM1 port at 115200 8N1 is an alternative.
2. Verify the download checksums. Use a disk imaging utility to write the
   **memstick image to a disposable USB stick** of at least 2 GB. Confirm
   its identity first. Imaging erases the stick. Boot that stick in UEFI mode.
3. Choose **Install** at the SwiftBSD welcome screen. Check the model,
   serial and size of the destination. Enter the name of an idle disk with
   512-byte logical sectors and at least 4 GiB. Blank input cancels.
4. Select `ufs` or `zfs`. Read the disk details again. Only type the exact
   erase phrase displayed by the installer if the whole disk can be erased.
5. After installation succeeds, shut down, remove the installer and choose
   the new disk's UEFI boot entry or its fallback EFI path. The installer
   leaves firmware boot order alone. Log in as `root` on the console.

## Persistence tests and limits

The text-login regression uses a disposable copy of an installer-created
raw disk. It writes and reads files as a guest, pings the QEMU gateway,
shuts down, boots again, then checks the disk under stock FreeBSD on the
same CPU. Use `--directories` to exercise directory operations. Add
`--indirect` to write and verify a 1 MiB file. On ZFS this workload uses
multiple intent records. The test requires FreeBSD media and QEMU.

```sh
python3 -B Tests/installed_root.py --arch amd64 --fs ufs --directories SwiftBSD-amd64-ufs.raw
python3 -B Tests/installed_root.py --arch arm64 --accel hvf --fs zfs SwiftBSD-arm64-hvf-zfs.raw
```

* The kernel pins boot binaries and selected configuration in memory.
  Additional native vnode entries grow on demand from the frame allocator.
  The native desktop keeps the first 131,040 persistent file slots in
  reserved RAM. More entries grow on demand from private pages. The
  addressable range depends on the boot memory layout, one slot per
  managed frame less 32 reserved indices. Actual capacity also depends
  on available memory and disk space. The legacy v7 snapshot format
  retains its 131,040-slot table. Expanded media use a 640 MiB resident
  payload cache. Large files can stream through it, but an individual
  mapping must fit in the window.
* UFS2 writes require a clean installer-labelled `SwiftBSD_RW` volume.
  The writer supports direct through triple-indirect maps, sparse files,
  growth across cylinder groups, truncation, hard links, symlinks,
  directory edits, and owner and mode changes. Free space, block geometry
  and scratch space limit transactions. Interrupted writes may require
  a foreground FreeBSD fsck. Keep backups.
* The experimental ZFS writer requires an exported, single-disk pool
  and verified free regions for an OpenZFS intent log. Use the default
  case-sensitive dataset without name normalization. New names must be
  valid UTF-8 of at most 255 bytes. The kernel reads pending log
  changes on every cold boot. Capacity depends on pool layout, available
  space, the boot index and runtime memory. One record holds at most
  7,816 data bytes. A sequential write batches up to eight records per
  device request, flush and readback. A failed request can leave a durable
  prefix. Recovery refuses to join a later record across a gap. Metadata also
  consumes records. The available space shown by `df` accounts for the
  remaining log as well as pool space. The 128 MiB boot index now holds
  2,097,151 records plus a blank successor. The writer excludes space
  touched by pending allocations and frees, reserves two thirds of free
  space for replay and verifies every destination before writing. The
  available figure is an upper bound for sequential
  data. A series of small changes will use the log faster. Check the
  record count with `--status` below.
  SwiftBSD does not yet implement general OpenZFS transaction groups or
  in-kernel log recycling. Renew the log offline before it fills.
* The tested devices are QEMU virtio-blk on both CPUs and Q35 AHCI SATA
  and PCIe NVMe on amd64. See the [Intel test guide](INTEL.md) for the
  controller requirements, firmware handoff and fail-closed checks.
  Physical PC validation is pending.

### Verify a desktop from stock FreeBSD

The following regression installs jq from Xfce Terminal on a private
copy, cold boots it, runs the program and checks package integrity.
A matching stock FreeBSD VM then mounts the root and verifies the
home and root markers, the SQLite header and the installed ELF.
Use `--online` for quarterly or omit it for the offline fixture.
Add `--links` to exercise replacement, symlinks, hard links, chained moves
and modes. Use `--sparse` to write one byte after a 32 GiB hole on the
20 GiB disk and check its physical allocation from FreeBSD. On UFS this
also checks the exact 512-byte block count against SwiftBSD. Pending
ZFS data can report a logical estimate until OpenZFS commits the log.
Add `--writeback` to rewrite a 2 MiB file, check the final bytes and
limit ZFS log consumption when most of the bytes are unchanged.
For UFS, `--many-files` asks stock FreeBSD to prepare 132,000 files
under the home directory before launching Xfce. The test creates more
files and hard links, reboots, then checks the results from FreeBSD.

The extended `--online --firefox` regression also asks Xfce
Terminal to install Firefox, tests a browser tab after a cold boot, and
checks the libdeflate hard links from FreeBSD. Use a disposable disk
and allow time and space for the dependency downloads. Use
`--online --editors` to install Vim and Neovim, type in both terminal
windows and check their saved text after reboot. For ZFS, adding
`--links --checkpoint` runs a third SwiftBSD boot after a FreeBSD import and
export. It appends through a hard link and uses FreeBSD again to
validate the new bytes, both names and the symlink.

```sh
python3 -B Tests/installed_desktop.py --arch arm64 --accel hvf --fs ufs SwiftBSD-arm64-ufs.raw
python3 -B Tests/installed_desktop.py --arch amd64 --fs zfs --links --checkpoint SwiftBSD-amd64-zfs.raw
```

## Test ZFS recovery on disposable images

```sh
python3 -B Tests/zfs_write.py amd64 --interruption gap
python3 -B Tests/zfs_write.py arm64 --interruption torn
python3 -B Tests/zfs_write.py arm64 --rotation
python3 -B Tests/zfs_write.py arm64 --large-log
python3 -B Tests/installed_zfs.py --arch amd64 --mib 16 powered-off-test.raw
```

The first four commands generate new pools. The large-log test requires
the local Git history for `e5a79dc` and at least 10 GiB free. It writes
1,048,574 records with the old writer, appends data, a hard link and a
rename with the current writer and verifies them in stock FreeBSD. Old
kernels cannot read chains extended past their former limits. For an
existing installation, [upgrade a powered-off copy](#upgrade-the-console-in-an-existing-utm-machine)
and keep the original unchanged for rollback.

The last command operates on
copies, kills the guest immediately after fsync and checks both the crash
image and a cold reboot with stock FreeBSD, a scrub and zdb. Add `--fetch`
to obtain missing reference media. Use the matching architecture.

The rotation experiment requires a second set of verified free regions.
It preserves namespace operations and copies surviving records to a new
chain. A temporary bound at the inactive chain's end protects retries after
interrupted writes. Publishing the new chain requires an **atomic 512-byte
head replacement**. Ordinary block drivers cannot guarantee this under
power loss. The experiment performs no DMU transaction group commits.
It cannot increase the live file set beyond one chain.

Only the isolated test build uses `-DZFS_ROTATION_TESTS`. Never install
that build on a disk you want to keep. The test build lets a root `sync`
request rotation. On a disposable installed image with that build,
`Tests/installed_zfs.py --rotation` checks repeated rotation and reboot.
Add `--endurance --mib 16` to cycle through 8 GiB of cumulative data.
Production kernels do not read experimental alternate chains.

## Renew a SwiftBSD ZFS log

Desktop folders built with `native_bundle.py` include a **Renew** launcher
for each ZFS disk. Run `sync` and `/sbin/reboot -pq` in the guest. Wait for
the VM to close and open the matching Renew command before the log fills.
It uses the host Swift compiler, QEMU and pinned FreeBSD media, downloading
the latter if missing. It replays and verifies a private copy as described
below, then creates a new standalone desktop in a timestamped sibling folder.
Open **Start** in that new folder to continue. Keep the previous folder as
a backup. Each copy changes independently. Allow room for several working
copies of the disk. This offline step is still necessary for repeated use.

For the equivalent command from a checkout, use an unused output directory.

```sh
python3 -B Tools/distribution/native_bundle.py --renew-zfs --fetch --uncompressed \
  --arm64-zfs SwiftBSD-arm64-zfs.qcow2 --output SwiftBSD-renewed
```

After a clean guest shutdown, check how many write records SwiftBSD
can still use. The status check uses a temporary copy and does not boot
FreeBSD. A read-only result can also mean the pool lacks a usable log,
for example after another operating system imported and exported it.

```sh
python3 -B Tools/distribution/zfs_checkpoint.py --arch amd64 --status SwiftBSD-amd64-zfs.raw
```

For renewal, run the following commands from the SwiftBSD checkout.
Keep the original image as a backup. Choose a fresh output name
and allow space for temporary copies. The tool needs a host Swift compiler,
QEMU, qemu-img and matching FreeBSD 15.2 installer media. Use `--fetch`
to obtain missing media.

```sh
python3 -B Tools/distribution/zfs_checkpoint.py --arch amd64 --fetch \
  SwiftBSD-amd64-zfs.raw --output renewed.qcow2
python3 -B Tools/distribution/desktop_boot.py --arch amd64 renewed.qcow2
```

Substitute `arm64` and the appropriate disk for an ARM guest. The example
boots a desktop disk. For a console image use `boot_installed.py`. Input
and output may each be a raw image or a standalone qcow2 file. Only use
trusted SwiftBSD images. The tool gives FreeBSD the ZFS partition of a
private copy, imports and replays the pool, scrubs it, primes a new log,
exports and checks allocation accounting. It verifies the same pool and
boot dataset and a fully available new log before publishing the new file.
Keep using the new path for subsequent boots. An old launcher still
opens its original disk. This is an offline maintenance step.

## Measure startup reads

With the guest powered off, run the same Swift manifest walk against the
raw image and the matching manifest from its desktop build.

```sh
make .build/native-boot-io
.build/native-boot-io arm64 SwiftBSD-arm64-ufs.raw .build/natdesk/arm64-hvf/manifest.bin
.build/native-boot-io amd64 SwiftBSD-amd64-zfs.raw .build/natdesk/amd64/manifest.bin
```

Compare `read_requests` and `read_bytes` on the same input before and after
a change. They count calls to the root partition, including filesystem
metadata. The GPT checks happen separately. `host_time` measures only the
host-side file loading pass. Use the QEMU tests for time to login and Xfce.

## Boot contract and limitations

* FreeBSD's unmodified `boot1.efi` runs from the ESP and loads SwiftBSD
  from `/boot/loader.efi` on the root filesystem. The release loader is
  preserved as `/boot/loader.freebsd.efi`. This is a custom handoff, and
  a normal FreeBSD kernel or kernel modules are not installed.
* The Swift filesystem readers use partition-relative EFI Block I/O before
  exiting boot services. The login manifest supplies the release paths,
  lengths, directory metadata, links and four configuration files. All
  other nonempty regular files come from the installed partition. Changing
  file sizes or boot environments can prevent startup. The compact test
  profile omits `NATIVE_LOGIN=1` and boots a small shell directly.
* The UFS reader supports little-endian UFS2 with direct and indirect
  blocks, sparse regions and symbolic links. ZFS support is limited to
  compatible single-disk pools, 512-byte dnodes, regular files in the boot
  dataset, up to 128 KiB records, uncompressed or LZ4 data, and Fletcher4
  or SHA-256 checksums. Encryption, RAID, other datasets and ZFS symlink
  traversal are outside this boot path. Use the installer-generated layout.
* `make test-ufs2 test-zfs` runs offline reader tests. The commands
  `python3 -B Tests/ufs.py amd64` and `python3 -B Tests/zfs.py amd64`
  use FreeBSD to create additional test filesystems. Substitute `arm64`
  to run those checks on ARM. The boot checks verify the EFI handoff,
  installed hostname, startup scripts, process tree, shell and shutdown.
