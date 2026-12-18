# SwiftBSD desktop preview

This installer runs a FreeBSD 15.2 userland and Xfce on the SwiftBSD
kernel in a QEMU virtual machine. It needs Python 3.9 or newer on a Unix
host, a graphical QEMU system emulator with user networking, 6 GiB of
guest RAM plus host overhead, and a filesystem supporting sparse files.
The ARM64 installer includes accelerated and emulated kernels. The amd64
installer uses emulation. Neither needs a Swift toolchain on the user's
machine.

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

Xfce Terminal and Dillo open automatically. The guest logs in as root.
The network allows outbound IPv4 including access to host loopback.
Use trusted inputs and a disposable environment. Avoid personal credentials
and sensitive files. This preview has limited isolation and hardware support.
See [compatibility details](COMPATIBILITY.md).

In **Xfce Terminal**, use FreeBSD pkg to install software.

```sh
pkg update
pkg install -y neovim
nvim --version
pkg install -y firefox
firefox
```

Press Return in the **host** terminal to sync and shut down. Wait for
QEMU to exit before copying or moving the installation. The read-only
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

The installer refuses existing destinations. To try a new release, install
in a fresh directory. Keep the existing installation until you have verified
the new one. Removing the installation directory also removes its guest data.
