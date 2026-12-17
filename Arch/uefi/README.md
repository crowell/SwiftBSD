# x86_64 UEFI boot

Run these targets from the repository root using GNU Make. They reuse
the x86_64 kernel and its unmodified FreeBSD binaries. Building the EFI
application also requires Clang, `llvm-objcopy`, `lld-link` and Python 3.

| Command | Result |
| --- | --- |
| `make -f Arch/uefi/Makefile run` | Boot the demo and shut down |
| `make -f Arch/uefi/Makefile shell` | Boot into the serial shell, use `exit 0` to finish |
| `make -f Arch/uefi/Makefile smoke` | Test the interactive image through OVMF and QEMU |
| `make -f Arch/uefi/Makefile image` | Build the interactive disk at `.build/uefi/SwiftBSD.img` |

The 80 MiB image uses GPT, 512-byte sectors and one FAT32 EFI system
partition. Its only file is `EFI/BOOT/BOOTX64.EFI`, which embeds the flat
kernel and RAM filesystem. The build leaves a standalone copy under
`.build/uefi/SwiftBSD/EFI/BOOT/`. No disk mounting or device writes are needed.
QEMU uses the image read-only and a temporary overlay for firmware variables.

The default firmware paths point into UTM on macOS. With another OVMF
installation, override `OVMF_CODE` and `OVMF_VARS` with a matching x64
firmware and variable store. The latter defaults to raw outside UTM.
Set `OVMF_VARS_FORMAT=qcow2` for a QCOW2 variable store.

## Physical Intel machines

Only QEMU Q35 with OVMF has been tested. The unsigned application needs
x64 UEFI firmware that permits unsigned images, four-level paging, NX,
and a free contiguous physical range from 256 MiB through 640 MiB exclusive.
The loader reserves that range before writing it and exits boot services
before replacing firmware page tables. The kernel expects RDRAND for entropy.

After handoff the console requires a legacy COM1 UART at I/O port 0x3f8
with 115200 baud, 8N1. There is no display or USB keyboard driver. Many
modern machines lack a compatible UART. The kernel runs on a single CPU
and uses volatile storage. Physical power-off is unsupported.
