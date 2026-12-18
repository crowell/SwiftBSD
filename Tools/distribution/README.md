# SwiftBSD desktop preview

This installer runs a FreeBSD 15.2 userland and Xfce on the SwiftBSD
kernel in a QEMU virtual machine. It needs Python 3.9 or newer on a Unix
host, a graphical QEMU system emulator with user networking, 6 GiB of
guest RAM plus host overhead, and a filesystem supporting sparse files.
The direct ARM64 installer includes accelerated and emulated kernels.
The amd64 installer uses emulation. No Swift toolchain is needed to run
the guest.

The optional `-uefi-` installers boot a read-only GPT disk through EDK2.
On ARM64 they use 7 GiB of RAM and require the accelerator in the file
name. Choose `hvf` for Apple silicon virtualization or `tcg` for emulation.
On amd64 use `tcg` with 6 GiB. The launcher searches QEMU's share directory
and UTM on macOS. Supply `--code PATH` for a different EDK2 firmware and
`--variables PATH` for the matching amd64 OVMF variable template. The
template is used in snapshot mode.

On a FreeBSD host, install the prerequisites with `pkg install python3 qemu`
as an administrator. The `python3` package supplies the command used by
the launcher. The graphical `qemu` package includes both system emulators
and the EDK2 files. Choose a `-uefi-tcg-` installer for firmware boot.
Run the installer and launcher as your regular desktop user.

## Install

Obtain a trusted installer for your architecture and verify its SHA-256
against the distributor's value before running it. A checksum shipped
alongside the installer detects damage but does not authenticate the
distributor. Use a new directory under your account. No root privileges
or physical disks are involved.

```sh
python3 SwiftBSD-aarch64-REVISION.pyz "$HOME/SwiftBSD"
"$HOME/SwiftBSD/swiftbsd" --verify
"$HOME/SwiftBSD/swiftbsd"
```

Use the actual filename, including the revision. The installer creates
a 32 GiB sparse `data.raw` by default. Choose a size with `--disk-gib 16`
or another whole number from 4 through 64. Two snapshots share the disk,
so under half its logical size is available for guest files. Leave space
on the host as the disk grows.

## Use

On macOS you can also double-click `SwiftBSD.command` in the installation
folder. Keep the Terminal window open while QEMU is running.

Xfce Terminal and Dillo open automatically. The guest logs in as root.
The network allows outbound IPv4 including access to host loopback.
Use trusted inputs and a disposable environment. Avoid personal credentials
and sensitive files. This preview has limited isolation and hardware support.
See [compatibility details](COMPATIBILITY.md).

In **Xfce Terminal** or at a serial root login, use FreeBSD pkg to
install software. Both use the signed FreeBSD quarterly catalogue.
Check `pkg -vv` for the enabled repository and trusted fingerprints.

```sh
pkg update
pkg install -y neovim
nvim --version
pkg install -y firefox
firefox
```

For direct boot, press Return in the **host** terminal to sync and shut
down. With UEFI, run `sync && /sbin/reboot -pq` in **Xfce Terminal**.
Wait for the guest to halt, then close QEMU before copying or moving
the installation. The read-only
system image stays separate from `data.raw`, which stores the home
directory, package database, downloads, and files added by packages.
Keep a backup of the stopped VM before an upgrade.

| Host command from the installed directory | Effect |
| --- | --- |
| `./swiftbsd --firefox` | Start an installed Firefox and Xfce Terminal |
| `./swiftbsd --console` | Boot to the FreeBSD serial login as root |
| `./swiftbsd --test` | Boot twice without public networking, check both apps and verify a temporary home file survives a cold boot |
| `./swiftbsd --verify` | Check installed hashes and disk snapshots |
| `./swiftbsd --accel tcg` | Use CPU emulation on an ARM64 installation |
| `./swiftbsd --qemu /path/to/qemu-system-aarch64` | Select an emulator explicitly |

The `--console`, `--firefox` and `--accel` options apply to direct boot.
UEFI starts both clients through FreeBSD's rc.local. Use the terminal
inside the guest to start additional applications. FreeBSD syslogd
records local messages in `/var/log/messages` for the current boot.
The UEFI `--test` command also exercises the keyboard and verifies that
the graphical shell can use the quarterly package configuration offline.

## Optional cron profile

UEFI installers with `-cron-` in their filename start FreeBSD cron at boot.
Run `crontab -e` in Xfce Terminal to edit root's jobs, `crontab -l` to list
them and `tail /var/log/cron` to check execution. The initial profile omits
the release maintenance schedules. The private user spool is in memory
and **crontabs disappear on reboot**. To keep a copy, run
`crontab -l > "$HOME/crontab.saved"` before shutting down. Review the saved
file before restoring it with `crontab "$HOME/crontab.saved"`. Jobs run
with root privileges in the guest.

## Identify the desktop components

In the guest, `/usr/local/share/swiftbsd/packages.json` lists the source
FreeBSD ports, versions and package archive checksums used for the initial
desktop. It includes the SHA-256 of the base distribution. Package license
files are under `/usr/local/share/licenses`. Use `pkg info` to see packages
added to the writable disk since installation.

## Update an installation

Shut down the guest and wait for QEMU to exit. Keep a backup and choose
a new directory outside the original installation. Use an installer for
the same CPU architecture. You can switch between direct and UEFI boot.

```sh
python3 SwiftBSD-aarch64-REVISION.pyz "$HOME/SwiftBSD-next" --from-installation "$HOME/SwiftBSD"
"$HOME/SwiftBSD-next/swiftbsd" --verify
"$HOME/SwiftBSD-next/swiftbsd" --test
```

The installer locks the stopped installation and verifies its runtime
files. It copies each intact snapshot of the package database, installed
files and home directory to an independent sparse disk, then verifies
the copy. If only one snapshot is valid, that snapshot supplies the data.
The new disk keeps the old size by default. Use `--disk-gib 64` to
grow it during migration. Shrinking a disk is unsupported.

A newer system image may include directories previously created by
packages. When the owner, group and mode match and no file flags are set,
the guest merges those directories under `/usr/local` on first mount.
It preserves the package files. If the latest intact snapshot conflicts
with the base image, the kernel leaves the disk offline to protect that
snapshot. Check the new installation with
`--test` before relying on it.

The original installation stays in place. Start the new installation
with `"$HOME/SwiftBSD-next/swiftbsd"` and check your files and packages
before removing the old directory. Removing either directory also
removes its copy of the guest data.
