# Intel AHCI and NVMe root disks

The amd64 native login and Xfce kernels have polled AHCI and NVMe block
drivers for the disk selected by FreeBSD's EFI boot loader. Tests use QEMU
Q35 for the console and QEMU PC for Xfce. **Physical Intel PCs have not
been verified.**
Use a disposable test machine, back up your data and disconnect unrelated
storage before testing. Installing erases the selected disk.

## Install or test in a VM

Follow the [bsdinstall guide](BSDINSTALL.md) for the amd64 UEFI ISO or
USB installer and [PC prerequisites](README.md#physical-intel-machines).
The console image boots to a FreeBSD login. The desktop is a separate
build. The installer boots FreeBSD and the installed disk boots SwiftBSD.
Select UFS2 for initial hardware testing.

On the SwiftBSD console, check the output from `mount` and the startup
messages. Expect `AHCI SATA boot controller` or `NVMe boot controller`
and a read/write mount on `/`. SwiftBSD names the selected UFS root
`/dev/ada0p2` or `/dev/nda0p2`. A ZFS root uses `zroot/ROOT/default`.
If the kernel reports `FreeBSD base mounted read-only`, it has fallen
back to the boot cache. Avoid using that boot for persistence tests.

Try an ordinary file and a clean shutdown before starting the same disk
again. Use a fresh filename.

```sh
echo first-boot > /root/pc-storage-test
sync
/sbin/reboot -pq
```

After booting again, run `cat /root/pc-storage-test`. The
[filesystem limits](BSDINSTALL.md#persistence-tests-and-limits) still
apply. AHCI and NVMe provide disk access only. Native network adapters,
USB keyboard support after firmware exit and GPUs are separate concerns.

## Installed Xfce in QEMU

For a normal UFS login disk, use the [same-system Xorg and Xfce
instructions](BSDINSTALL.md#start-xfce-in-the-same-amd64-utm-machine).
To exercise the USB keyboard and each pointing device without COM1
or PS/2 on a private copy of an installed UFS disk, run

```sh
python3 -B Tests/native_video.py --arch amd64 --usb utm --virtio-vga SwiftBSD-amd64-ufs.raw
```

Use `--helper arm64` on an Apple silicon Mac for faster disk preparation.
To verify a fresh VirtIO installation under UTM's bundled firmware,
including writable root, input and X11 defaults, run

```sh
make -f Arch/uefi/Makefile .build/uefi/utm-qemu
python3 -B Tests/IntelConsole.py --qemu .build/uefi/utm-qemu --utm --verify-root ufs --verify-x11 SwiftBSD-amd64-ufs.raw
```

### Preloaded Xfce images

Use an [installed amd64 desktop disk](BSDINSTALL.md#amd64-under-qemu).
Choose `--controller ahci` for ICH9 SATA or `--controller nvme` for NVMe.
The default remains virtio. The desktop VM keeps its virtual framebuffer,
virtio network adapter and 6 GiB RAM layout. This tests the disk drivers
with the full desktop workload. Physical graphics and networking still
require separate hardware support.

The following test boots a private overlay twice. It checks the controller
after EFI exit and the read/write root mount, opens Dillo and Xfce Terminal,
installs packages from a local test repository and checks persistence.
Use `--fs zfs` with a ZFS image.

```sh
python3 -B Tools/distribution/desktop_boot.py --arch amd64 \
  --controller ahci --test --fs ufs SwiftBSD-amd64-ufs.raw
```

To verify persistence independently, run the same desktop workload on a
private copy, then mount the resulting root in a stock FreeBSD VM. FreeBSD
checks the home file, the SQLite package database and the installed
executable. This test uses virtio for the FreeBSD verification step.

```sh
python3 -B Tests/installed_desktop.py --arch amd64 --fetch \
  --controller nvme --fs zfs SwiftBSD-amd64-zfs.raw
```

To start Xfce with outbound IPv4 and **write directly to the named VM
disk image**, omit the test flags. Shut down cleanly from Xfce Terminal
with `/sbin/reboot -pq`.

```sh
python3 -B Tools/distribution/desktop_boot.py --arch amd64 \
  --controller nvme SwiftBSD-amd64-ufs.raw
```

In the packaged desktop folder, pass the same controller option to the
launcher, for example `"./Start amd64 UFS.command" --controller nvme`.

## How the kernel selects a disk

* During EFI startup, the loader requests the PCI I/O handle for the
  loaded image's device path. It saves the bus, device, function,
  SATA port or NVMe namespace, register BAR descriptor and GPT partition
  information. The handoff contains no firmware handles or pointers.
* After ExitBootServices, the Swift kernel maps a supervisor-only,
  uncached register window. It checks PCI class and BAR configuration
  and polls a single command at a time using reserved DMA buffers.
  It never scans other SATA ports or namespaces for a filesystem.
* Before mounting, the kernel checks both GPT copies, root partition
  GUID, location and size against the EFI path and verifies the UFS
  filesystem identity or ZFS pool, boot dataset and committed state.
  An unexpected layout disables native writes. I/O errors and timeouts
  disconnect the device. The driver does not retry a failed write.
* AHCI uses direct SATA, ATA DMA EXT and cache flush commands. NVMe
  uses one admin queue and one I/O queue with 4 KiB host pages,
  PRP lists and a transfer ceiling derived from Identify Controller.

The current drivers require a firmware-initialized, non-removable disk,
512-byte logical sectors, PCI segment zero and coherent identity DMA.
They require firmware-allocated register BARs and disabled MSI/MSI-X.
Intel VMD, RAID mode, active DMA remapping, hotplug, SATA port multipliers,
4Kn and NVMe protection metadata are outside this profile. Do not change
the firmware storage mode on a machine with an existing OS for this test.

## Reproduce the checks

Run `make test-nvme` for the host test. The simulated controller completes
commands immediately or withholds a completion while reporting a fatal
error. The test checks that the driver stops when the controller loses
readiness, fails or disappears, including when polling would be skipped.

From the repository root, build an amd64 console kernel and use a fresh
output path. The USB test boots a virtual xHCI installer, rejects invalid
selections, provisions an AHCI UFS disk and an NVMe ZFS disk, and boots
each installed disk by itself in QEMU. It requires the expected driver,
a writable root and a successful create, flush, readback and removal.

```sh
make -f Arch/uefi/Makefile native-efi NATIVE_LOGIN=1
python3 -B Tools/distribution/interactive.py --fetch --test-pc --login \
  --app .build/uefi/NativeLogin/EFI/BOOT/BOOTX64.EFI \
  --output SwiftBSD-amd64-memstick.img
```

For an existing amd64 raw login disk created by `bsdinstall.py`, select
either transport explicitly. The test uses a private copy, refuses
conflicting GPTs, checks the disk stayed unchanged, writes files on a
valid disk, verifies cold boot persistence and compares the contents
under stock FreeBSD. Substitute `--fs zfs` and a matching ZFS image to
exercise pool import and scrub.

```sh
for controller in ahci nvme; do
  python3 -B Tests/installed_root.py --arch amd64 --fs ufs \
    --controller "$controller" --check-refusal --directories --indirect \
    SwiftBSD-amd64-ufs.raw
done
```

For a console check without a UART, the following command boots QEMU with
a Broadwell CPU, the hypervisor bit hidden, GOP output and PS/2 input.
It uses a temporary snapshot and verifies the mount and a file copy by
reading screen pixels. Override the UTM firmware defaults with `--code`
and `--variables` for another EDK2 installation.

```sh
python3 -B Tests/IntelConsole.py SwiftBSD-amd64-ufs.raw \
  --login --native --bus sata --verify-root ufs
```

For an interactive boot that **writes the named disk image**, use a VM
copy you can discard.

```sh
python3 -B Tools/distribution/boot_installed.py --arch amd64 \
  --writable --controller nvme SwiftBSD-amd64-ufs.raw
```
