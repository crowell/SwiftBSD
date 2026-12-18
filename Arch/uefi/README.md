# SwiftBSD UEFI boot

Run these targets from the repository root using GNU Make. Each image
includes the kernel and unmodified FreeBSD binaries. Building the EFI
application also requires Clang, `llvm-objcopy`, `lld-link` and Python 3.

For a bootable installer CD and blank UTM machine, see
[Install SwiftBSD from an ISO](INSTALL.md). Use the `iso` and `iso-arm64`
targets for the installer. The `.img` files below are disk images.

## x86_64 with OVMF

| Command | Result |
| --- | --- |
| `make -f Arch/uefi/Makefile run` | Boot the demo and shut down |
| `make -f Arch/uefi/Makefile shell` | Boot the serial shell and finish with `exit 0` |
| `make -f Arch/uefi/Makefile smoke` | Test the interactive image through OVMF and QEMU |
| `make -f Arch/uefi/Makefile image` | Build the interactive disk at `.build/uefi/SwiftBSD.img` |
| `make -f Arch/uefi/Makefile single-user` | Start the compact system with FreeBSD `/sbin/init -s` |
| `make -f Arch/uefi/Makefile smoke-init` | Test the compact single-user boot |
| `make -f Arch/uefi/Makefile world-image` | Build the full disk at `.build/uefi/Full.img` |
| `make -f Arch/uefi/Makefile world` | Start the full FreeBSD base in single-user mode |
| `make -f Arch/uefi/Makefile smoke-world` | Test full-base boot, shell commands and shutdown |

The root makefile also provides `make system-uefi` for multi-user boot
with the persistent virtio data disk and IPv4. `make desktop-uefi` adds
SwiftBSD's experimental graphical console to this QEMU configuration.
The isolated multi-user image is available with `make multi-user-uefi`.

The compact 80 MiB image uses GPT, 512-byte sectors and one FAT32 EFI system
partition. Its only file is `EFI/BOOT/BOOTX64.EFI`, which embeds the flat
kernel and RAM filesystem. The build leaves a standalone copy under
`.build/uefi/SwiftBSD/EFI/BOOT/`. No disk mounting or device writes are needed.
QEMU uses the image read-only and a temporary overlay for firmware variables.

The default firmware paths point into UTM on macOS. With another OVMF
installation, override `OVMF_CODE` and `OVMF_VARS` with a matching x64
firmware and variable store. The latter defaults to raw outside UTM.
Set `OVMF_VARS_FORMAT=qcow2` for a QCOW2 variable store.

## Full FreeBSD base

The full image places `BASE.IMG` at the root of the same EFI system
partition. The EFI application embeds the kernel from
`.build/x86_64/Full.elf`. It opens the boot device through EFI Simple
File System, reads `BASE.IMG` in chunks of up to 1 MiB and checks the
SBF1 magic, amd64 machine ID, build-time length and exact end of file.
These checks establish the image format and size. They do not authenticate
the contents. The kernel makes the preloaded volume read-only.

The loader requires an additional contiguous GiB of free physical memory
from 1 GiB through 2 GiB exclusive. The full-image Q35 targets use
2560 MiB of guest RAM. With 3 GiB, Q35 can place the PCI memory gap and
OVMF allocations lower, overlapping the required range. If the allocation
fails, the loader reports it before leaving firmware.

At the single-user prompt, press Return for `/bin/sh`. Use
`/sbin/reboot -pq` to shut down the emulated system.

## Xfce package disk in QEMU

Build a single GPT boot disk containing the EFI application, the Swift
kernel, the FreeBSD base and Xfce. Run the smoke test with a new disposable
4 GiB data disk. Both commands use the same release and package verification
as the BIOS desktop. Add `STAGE_FLAGS=--offline` to require cached packages.

```sh
make -f Arch/uefi/Makefile packages-image
make -f Arch/uefi/Makefile smoke-packages
```

The boot image is `.build/uefi/XfcePackages.img`. Its FAT32 partition
contains `EFI/BOOT/BOOTX64.EFI` and `BASE.IMG`. The test boots the read-only
image through OVMF, waits for FreeBSD rc and login, verifies a write to
`/data`, starts stock Xorg and Xfce, checks Dillo and Xfce Terminal with a
running shell and powers off. No QEMU kernel or memory loader is used.

This profile needs the i440fx machine (`pc,max-ram-below-4g=3G`) with 6 GiB
of RAM. The loader reserves physical memory from 256 to 2304 MiB and from
4096 to 6896 MiB, with exclusive upper bounds. The upper range holds two
GiB of guest frames and 752 MiB for package storage. Keeping the storage
above the PCI gap leaves OVMF's low memory allocations untouched. The
test attaches the boot disk at PCI slot 7, the writable virtio data disk
at slot 5 and the network adapter at slot 6. Firmware variables use a
temporary overlay.

## ARM64 with EDK2

The AArch64 EFI application boots a QEMU virt guest from a GPT disk
containing `EFI/BOOT/BOOTAA64.EFI` and `BASE.IMG`. It takes the device
tree from the EFI configuration table and checks the available RAM before
copying the kernel and the staged FreeBSD filesystem into place. The
kernel takes over at EL1 after the application exits boot services.

```sh
make -f Arch/uefi/Makefile system-arm64-image
make -f Arch/uefi/Makefile packages-arm64-image
make -f Arch/uefi/Makefile smoke-system-arm64
make -f Arch/uefi/Makefile smoke-packages-arm64
```

The default TCG images are `.build/uefi/SystemARM64.img` and
`.build/uefi/XfcePackagesARM64.img`. On Apple Silicon add `ACCEL=hvf`
to build and test the GICv3 variants, which have a `-hvf.img` suffix.
Override `ARM_CODE` to point at another `edk2-aarch64-code.fd` file.
Use `STAGE_FLAGS=--offline` with a complete local package cache.

The system profile takes 3 GiB of RAM and the desktop 7 GiB. The top
GiB stays available for firmware. Some EDK2 builds also keep boot
services in the 64 MiB page table arena at 0x44000000. The loader reserves
the RAM on either side, verifies that the final EFI map permits reclaiming
the arena and leaves it untouched until boot services have exited.
QEMU uses `acpi=off` to publish the
device tree. The immutable boot disk is on virtio PCI. The kernel uses
legacy virtio MMIO for the writable data disk and network adapter. The
tests create fresh data files and boot without direct kernel injection.

## Start Xfce from the guest

Set `AUTOSTART=1` for a separate image in `.build/uefi/standalone/`.
FreeBSD's `rc.local` starts Xorg, Xfce, Dillo and Xfce Terminal as root.
The tests wait for both windows before sending any input on the serial
console, then check the X window tree, screen contents and disk writes.

```sh
make -f Arch/uefi/Makefile smoke-packages AUTOSTART=1
make -f Arch/uefi/Makefile smoke-packages-arm64 ACCEL=hvf AUTOSTART=1
```

Use `ACCEL=tcg` for emulated ARM64. The [installer](../../Tools/distribution/README.md)
provides a persistent data disk and a graphical launcher. Run
`sync && /sbin/reboot -pq` in the guest before closing QEMU. The standalone
desktop also starts FreeBSD newsyslog and syslogd with Internet sockets
disabled. Its test sends a local message and checks `/var/log/messages`.

Add `ONLINE_FIREFOX=1` to either autostart smoke command to exercise the
public FreeBSD quarterly repository. This test downloads packages over
IPv4 into a fresh, disposable 32 GiB sparse guest disk. It issues the
installation through the virtual keyboard in Xfce Terminal, verifies
dependencies, checksums and the libdeflate hard link, then starts a second
guest with external networking disabled. It opens Firefox from the desktop
terminal, checks a rendered page and opens and closes another tab. Allow
time for the full dependency download, extraction, verification and reboot.

## Optional cron desktop

The `cron-image` and `cron-arm64-image` targets build a separate standalone
desktop in `.build/uefi/cron/`. FreeBSD rc mounts a root-only tmpfs at
`/var/cron/tabs` and starts the stock cron daemon. These images start with
no scheduled jobs. The release maintenance schedules and atrun entries
are omitted from this profile. User crontabs disappear at reboot.

With the verified desktop package caches populated, run the tests offline.

```sh
make -f Arch/uefi/Makefile smoke-cron STAGE_FLAGS=--offline
make -f Arch/uefi/Makefile smoke-cron-arm64 ACCEL=hvf STAGE_FLAGS=--offline
```

The smoke test checks daemon status, mount permissions and an empty root
spool. It uses FreeBSD ed through `crontab -e`, checks `crontab -l`, waits
for the next minute boundary, verifies job output and the corresponding
`/var/log/cron` record, then removes the test job. The guest has no public
network access during this test. To build a matching installer, use
`python3 Tools/distribution/build.py --arch arm64 --uefi hvf --cron --test`
or `--arch amd64 --uefi tcg --cron --test`.

## Physical Intel machines

Only QEMU with OVMF has been tested. The unsigned application needs
x64 UEFI firmware that permits unsigned images, four-level paging, NX,
and a free contiguous physical range from 256 MiB through 640 MiB exclusive.
The loader reserves that range before writing it and exits boot services
before replacing firmware page tables. The kernel expects RDRAND for entropy.

Both loaders check for a working RDRAND instruction and a 16550-compatible
COM1 UART at I/O port 0x3f8. On failure the UEFI loader reports the missing
requirement to the firmware console before exiting. The BIOS loader prints
a diagnostic on the boot display and halts.

Connect the serial console at 115200 baud, 8N1. The UART probe checks the
scratch register and cannot confirm that a cable or terminal is connected.
A USB serial adapter on the target PC cannot replace COM1. There is no
display or USB keyboard driver after handoff. The kernel runs on a single
CPU with volatile storage. Physical power-off is unsupported. Outside
supported QEMU TCG configurations, scheduling is cooperative. Short,
bounded TSC polling intervals allow the scheduler to wait for deadlines
if the counter is calibrated and advancing. This consumes CPU while idle.

`make check-intel` uses an emulated Broadwell CPU with the hypervisor bit
hidden. It verifies a full login, a sleep spanning multiple polling intervals,
and a halted CPU with interrupts masked. A private QEMU monitor checks the
final CPU state. This exercises the fallback path under emulation.

## Console login image

Use `make image-login-uefi` at the repository root to build the self-contained
800 MiB GPT disk at `.build/uefi/Multi.img`. It uses the same full-volume
loader as `Full.img` and boots the kernel with the ordinary FreeBSD init path.
`make multi-user-uefi` boots it in QEMU, and `make smoke-login-uefi` verifies a
fresh local login through getty, PAM, and the shell. The initial root account
has no password. Keep the guest isolated. Use the whole image for testing,
since the EFI application needs `BASE.IMG` on its boot volume.
