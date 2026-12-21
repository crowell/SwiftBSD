# SwiftBSD-M flash storage

Use `fs status` to check for a filesystem without changing anything.
The shell never formats the chip on boot or when a command encounters an
unknown volume. If you see `fs: I/O error`, the driver could not identify
the chip or complete an operation. Check the board and try reading again.

**Formatting discards the contents of the XIAO's 2 MiB external flash.**
Back up anything important with the original application first. The
bootloader's `CURRENT.UF2` covers the firmware and does not back up this
chip. To initialize the volume, run `fs format CONFIRM` only if you are
ready to lose any existing data. An already mounted volume needs no format.

## Try it in QEMU

From the repository root, run `make swiftbsd-m-qemu`. The MPS2 model uses
2 MiB of guest SRAM starting at `0x20100000` to emulate NOR. A guest
`reboot` preserves the files. Exiting QEMU discards them.

```text
swiftbsd-m# fs format CONFIRM
fs: formatted
swiftbsd-m# write note hello
note: 5 bytes
swiftbsd-m# append note !
note: 6 bytes
swiftbsd-m# ls
note 6
swiftbsd-m# df
6 bytes, 509/510 sectors free, 1/64 files
swiftbsd-m# reboot
```

After the next prompt, `cat note` should print `hello!`. On the XIAO, reopen
the serial port after reboot. Use `rm note` to delete the test file.

## Commands and limits

| Command | Action |
| --- | --- |
| `fs id` | Read the JEDEC chip ID on hardware. |
| `fs status` | Check the chip and both directories. |
| `fs format CONFIRM` | Replace the directory with an empty one. |
| `ls` | Print filenames and lengths in bytes. |
| `df` | Show file bytes, free sectors and directory slots used. |
| `write NAME [text]` | Create or replace a file. Omitting text makes an empty file. |
| `append NAME [text]` | Add text at the end, creating the file if needed. |
| `cat NAME` | Print contents, then report any checksum mismatch. |
| `rm NAME` | Remove a file and release its sectors. |

The directory holds 64 case-sensitive names, each 1–23 characters drawn
from ASCII letters, digits, dots, hyphens and underscores. The names `.`
and `..` are reserved. The shell trims outer spaces. It writes the remaining
text literally, without adding newlines or separators. Use repeated
`append` commands for text longer than one input line. Output replaces
non-printable bytes with `?`.

## Persistent executables

`/flash/NAME` and the bare name `NAME` refer to the same stored file.
On an already mounted volume, close the terminal and run the following
from the repository root with the actual port. This replaces the file
`hello` on external flash. For a volatile copy, use `/bin/hello` instead.

```sh
make swiftbsd-m-userspace
python3 Tools/xiao_upload.py /dev/cu.usbmodem101 .build/swiftbsd-m/user/hello.elf /flash/hello
```

Reopen the terminal, check `ls /flash` and enter `run /flash/hello`.
The uploader verifies the length and CRC before committing the file.
The loader checks the stored file checksum and ELF layout on launch.
It never starts an uploaded program automatically. The upload limit is
24 KiB per file. A program can read files under `/flash`. Only the shell
can modify that volume.

## Layout and failure handling

[The filesystem](../Arch/armv7em/flashfs.c) uses two 4 KiB directory
sectors followed by 510 data sectors. Even one byte takes a whole data
sector. Updates allocate replacement sectors before releasing old ones.
Appending retains full sectors but needs space to replace the partial last
sector. On a full volume, delete an unneeded file first.

Each change writes and verifies the data before committing a new directory
into the alternate sector. At each command, the shell checks the directory
checksums and chains and chooses the latest valid generation. If a write
was interrupted, read the file again to see which generation survived.
File checksums are checked during `cat`. Deleting or formatting leaves
old data on the chip until those sectors are reused. Directory sectors
alternate on every update, so avoid frequent logging.

[The driver](../Arch/armv7em/flash.c) requires the [Puya P25Q16H][puya] ID
`85 60 15` and uses single-lane SPI on the board's dedicated
[QSPI pins](https://wiki.seeedstudio.com/xiao-ble-qspi-flash-usage/).
It uses P0.21 for the clock, P0.25 for chip select, P0.20/P0.24 for
MOSI/MISO and pull-ups on P0.22/P0.23 for WP/HOLD. It leaves the exposed
SPI pins available. The QEMU model and [host tests](../Tests/flashfs.c)
exercise the filesystem independently of physical flash timing.

[puya]: https://www.puyasemi.com/download_path/%E6%95%B0%E6%8D%AE%E6%89%8B%E5%86%8C/Flash%20%E8%8A%AF%E7%89%87/P25Q16H_Datasheet_V2.1.pdf#page=49
