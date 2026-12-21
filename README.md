# SwiftBSD

<img align="right" src="Docs/images/swiftbsd.png" width="132" alt="A red swift in flight">

SwiftBSD is an experimental kernel written in Embedded Swift. It runs
unmodified FreeBSD 15.2 binaries on **arm64** and **amd64**.

FreeBSD supplies the userland, from `/sbin/init` and `/bin/sh` to Xorg
and Xfce. SwiftBSD loads the ELF binaries, schedules their threads and
handles their system calls.

## Run Xfce in QEMU

On Apple silicon, start with the Xcode Command Line Tools and Python 3.9+.
If you use Homebrew, run these commands from the repository root.
For other setups, see the [host requirements](Docs/Running.md#check-the-host).

```sh
brew install qemu zstd openssl@3
python3 Tools/run.py --arch arm64 --accel hvf --cpus 4 \
  --packages --apps --bootstrap-swift --fetch
```

The first run downloads a Swift toolchain into `.tools`, fetches FreeBSD
and its desktop packages, and builds the kernel. QEMU starts a 6 GiB
guest with Xfce Terminal and the Dillo browser open. To emulate an Intel
guest, replace `--arch arm64 --accel hvf` with `--arch x86_64`.

On ARM64, drag a corner of the QEMU window and pause for a second.
Xfce adjusts its resolution. Check the active size with `xrandr --current`.
Add `--gpu ramfb` to keep a fixed 1024×768 desktop.

The desktop runs as **root** and can reach the host network. Use a
disposable VM and trusted software.

In Xfce Terminal, check the kernel version and install `tree` from FreeBSD’s
quarterly repository.

```sh
uname -a
pkg install -y tree
tree -L 1 /
```

Press **Return in the host terminal** to sync the disk and shut down.
The base image is read-only. Your packages and Xfce home directory
persist on a separate disk in `.local/`. Run the same Python command to
boot it again.

## Install to a virtual disk

For a writable root filesystem, use the [FreeBSD installer](Arch/uefi/BSDINSTALL.md)
with a blank virtual disk. Start with UFS2. Single-disk ZFS still requires
[offline log renewal](Arch/uefi/BSDINSTALL.md#renew-a-swiftbsd-zfs-log).
There’s also an [offline Xfce ISO for UTM](Arch/uefi/INSTALL.md).

## SwiftBSD-M on Cortex-M4

Run `make check-swiftbsd-m` to boot the Embedded Swift shell in QEMU, check
USB control requests and build a Seeed XIAO nRF52840 UF2. Use
`make swiftbsd-m-qemu` for an interactive session. This microcontroller
target shares the ready queue and console with SwiftBSD. It supports
preemptive background jobs, external flash files, GPIO, ADC, I²C, SPI and
an optional Bluetooth LE Nordic UART service. Run `make swiftbsd-m-demo`
to try `./hello` and `./ticker &` in QEMU. The shell loads independent
[Embedded Swift executables](Userland/SwiftBSD-M/README.md) into protected
RAM at runtime. Programs access files, devices and task information through
system calls. Run `make swiftbsd-m-web` and type `web start` to try the
[on-device Swift web server](Docs/SwiftBSD-M-web.md). See the
[USB-C setup, commands and board tests](Docs/SwiftBSD-M.md).

Run `make check-swiftbsd-m-native` to test the optional
[native FreeBSD utilities](Docs/SwiftBSD-M-native.md) on Cortex-M4.
One ARM executable provides a Bourne-style shell and 24 utilities. Try
`make swiftbsd-m-native-qemu`, then type `sh` at `swiftbsd-m#`. At the
`rescue$` prompt try `for x in red blue; do echo $x | tr a-z A-Z; done`.
Type `exit` to return to the Swift console.

On the [XIAO nRF52840 or Sense](Docs/SwiftBSD-M-211.md), run
`make check-swiftbsd-m-211` to test the optional 2.11BSD userland.
This target fetches 14 original PDP-11 programs. Type `bsd` for the
Bourne shell, or try `bsd -c echo hello | grep hello`. The Sense
dashboard displays tilt, acceleration, angular velocity and an opt-in
microphone spectrum over the same USB cable.

## Kernel development

The kernel builds with Swift’s strict memory safety checks and
`-no-allocations`. The [design notes](DESIGN.md) explain how the kernel
boots, manages memory and isolates unsafe operations.

Up to four CPUs can run user threads and service system calls. Private
memory mappings, pipes and independent file transfers can run in parallel.
On VirtIO disks, UFS groups writes to separate extents under one commit.
ZFS orders writes through one intent log. Xorg uses software rendering.
Physical Intel hardware remains unverified.

- [Boot options, package disks and serial login](Docs/Running.md)
- [FreeBSD compatibility and known gaps](COMPATIBILITY.md)
- [Tests and benchmarks](Docs/Testing.md)
- [SMP design and measurements against FreeBSD](Docs/SMP.md#step-3-measurements)
- [Intel graphics and Wi-Fi driver work](Drivers/README.md)
