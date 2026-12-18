# Install SwiftBSD from an ISO

Use a new virtual machine. These preview ISOs boot through UEFI, install
offline and start FreeBSD 15.2 userland, Xfce, Dillo and Xfce Terminal on
the Swift kernel. They support specific QEMU VirtIO devices. **Do not
write an ISO to a physical computer's disk.** The installer cannot set up
a typical PC's SATA or NVMe storage, graphics and USB input.

## Install in UTM on macOS

Choose one matching pair. Use ARM64 on Apple silicon for hardware acceleration.

| VM bundle | Installer CD | Guest memory |
| --- | --- | --- |
| SwiftBSD-arm64.utm | SwiftBSD-arm64-hvf.iso | 7 GiB |
| SwiftBSD-amd64.utm | SwiftBSD-amd64.iso | 6 GiB |

1. Open the blank `.utm` bundle in UTM. Each has one new 32 GiB virtual
   disk that grows as you use it. Leave the custom QEMU arguments intact.
2. In the VM's [removable drive menu](https://docs.getutm.app/basics/basics/),
   select the matching ISO and start the VM.
3. Confirm the architecture and disk size on the installer screen. Click in
   the VM, type `INSTALL` and press Return. Esc cancels before installation.
4. When you see **Installation complete**, press Return to power off.
   Eject the ISO from the CD drive in UTM. Keep the virtual hard disk.
5. Start the same VM again. Xfce opens automatically. For a clean shutdown,
   run `sync && /sbin/reboot -pq` in Xfce Terminal.

The guest runs as **root** with outbound IPv4. Use trusted software and
keep private credentials out of this experimental system. The base is
read-only. Your home directory under `/data/home` and the package store
persist. Two snapshots share a 31 GiB data partition, leaving about
15 GiB for files. Use `df -h /data` to check space.

If the installer comes back, turn off the VM and eject the ISO. If it
reports an occupied disk, keep that disk intact. Use a fresh bundle for
a new install. There is no upgrade or erase option.

## Build from the SwiftBSD source tree

Start with the [desktop build prerequisites](../../README.md#boot-xfce-with-a-browser-and-terminal).
Run the commands below in the project root. To build only one architecture,
use the matching pair of commands. The VM generator needs macOS, UTM and
`qemu-img`. Users with a ready-made bundle and ISO only need UTM.

```sh
make -f Arch/uefi/Makefile iso-arm64 ACCEL=hvf
python3 Tools/distribution/utm.py arm64 SwiftBSD-arm64.utm

make -f Arch/uefi/Makefile iso
python3 Tools/distribution/utm.py amd64 SwiftBSD-amd64.utm
```

The ISOs appear under `.build/uefi/standalone/`. The generator refuses
to replace an existing bundle. Keep the ISO outside the bundle so UTM
can attach and eject it. For offline builds with a populated FreeBSD
package cache, add `STAGE_FLAGS=--offline`. For emulated ARM64 with GICv2,
`ACCEL=tcg` builds `SwiftBSD-arm64.iso`. The ARM64 UTM bundle above uses
GICv3 and needs the HVF variant.

## Verify the installer

```sh
python3 -B -m unittest discover -s Arch/uefi -p 'test_*.py'
make test-virtio-block
make -f Arch/uefi/Makefile smoke-iso-arm64 ACCEL=hvf
make -f Arch/uefi/Makefile smoke-iso
```

The QEMU tests use temporary disks with external networking disabled.
They check cancellation, an occupied sector far from the partition tables
and a damaged payload, then install to a blank 5 GiB disk. They remove the
CD, boot Xfce twice, type into Xfce Terminal, check persistence and compare
both GPTs and every byte of the EFI partition. Firmware paths can be
overridden as described in the [UEFI guide](README.md).

## How it works

The El Torito boot image contains a small EFI application. It accepts one
writable, non-removable VirtIO disk with 512-byte sectors, sized in whole
GiB from 5 to 65. It checks every sector for zeros and verifies the entire
payload in RAM before writing. It reads back the writes and publishes the
primary GPT last. CRCs detect corruption. Verify the ISO's SHA-256 with a
trusted source before booting it.

The first partition contains the SwiftBSD EFI loader, kernel and immutable
system image. The second holds the existing SwiftBSD v7 data volume.
The kernel validates the partition table, bounds and volume identity
before enabling data writes. It also supports the original pair of separate
boot and data disks.

FreeBSD's [bsdinstall](https://cgit.freebsd.org/src/tree/usr.sbin/bsdinstall/scripts/auto)
uses FreeBSD disk management, root filesystems and boot configuration.
SwiftBSD currently needs its own EFI handoff and storage format. An ordinary
FreeBSD UFS or ZFS installation cannot boot by replacing its kernel file.
