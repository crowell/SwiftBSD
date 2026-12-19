# Running SwiftBSD

Run commands from the repository root. For Xfce with online packages,
start with the [desktop instructions](../README.md#run-xfce-in-qemu).
For a writable root disk, see [bsdinstall](../Arch/uefi/BSDINSTALL.md)
or [ARM64 on UTM](../Arch/uefi/BSDINSTALL.md#run-the-installed-arm64-system-in-utm-with-hvf).

## Check the host

Add `--doctor` to a launcher command to check its prerequisites without
downloading, building or booting anything.

```sh
python3 Tools/run.py --doctor --packages --fetch --bootstrap-swift
```

The macOS bootstrap checks the Swift.org 6.4.3 package hash and signature
and extracts the toolchain into `.tools/swift`. To prepare it for a Make
target, run `Tools/bootstrap-swift-macos.sh` directly.

On other hosts, omit `--bootstrap-swift`. Install GNU Make, Python 3.9+,
curl, tar, OpenSSL, zstd, Clang, LLD and Swift with the Embedded standard
library for the guest target. The x86_64 build also uses `llvm-objcopy`.
Use standalone QEMU with Cocoa, GTK or SDL for a graphical session.
See the [firmware requirements](../Arch/uefi/README.md) for UEFI boots.

## Desktop options

Choose one mode for `python3 Tools/run.py`. Add `--fetch` on the first
run of each architecture. The launcher defaults to arm64 on Apple silicon
and x86_64 elsewhere. It selects HVF where available and TCG otherwise.

| Mode | Network | What survives shutdown |
| --- | --- | --- |
| `--quick` (default) | None | Nothing |
| `--system` | IPv4 | Files saved under `/data` |
| `--packages` | IPv4 | Packages, Xfce home under `/data/home` and other files in `/data` |

Use `--cpus 4` for four virtual CPUs. The default is one. Add `--apps`
to open Terminal and Dillo, or `--firefox` on a package disk where you
have already installed Firefox. See the [Xfce guide](../Tools/desktop/README.md)
for input, graphics and Firefox tests.

The launcher logs in as root. QEMU user networking lets the guest reach
services on the host, including loopback. There are no port forwards.
Use trusted software. Press Return in the host terminal to sync and
stop QEMU before copying a disk or starting another VM on it.

## Package disks

An interactive `--packages` guest uses FreeBSD quarterly over HTTPS.
The launcher prints `FreeBSD quarterly via guest HTTPS`. If you see
`Updating Local repository catalogue`, check for `--local`, `--include`
or a serial package boot. These select a smaller repository and a
different disk. Omit them to use quarterly.

New online disks live at `.local/xfce-repo-arm64.raw` or
`.local/xfce-repo-x86_64.raw`. Older 1.5 GiB default disks migrate to
a sibling ending in `.v7.raw`. The launcher retains the original.
A custom `--data-disk` path skips migration.

The default 16 GiB sparse disk holds two snapshots. Each has room for
about 7.9 GiB of data and 131,040 entries. A nonempty file takes at least
64 KiB. Check both limits with `df -hi /data` in the guest. Use
`--disk-gib 32` to create a larger disk. The supported range is 4–64 GiB.

To expand a stopped disk, supply its actual filename and a new output
path. Keep each disk with its original guest architecture.

```sh
python3 Tools/data-disk.py --desktop --size-gib 32 --expand-to .local/larger.raw .local/xfce-repo-arm64.raw
python3 Tools/run.py --arch arm64 --packages --apps --data-disk .local/larger.raw
```

To distribute a [standalone desktop](../Tools/distribution/README.md),
run `python3 Tools/distribution/build.py --arch arm64 --fetch --test`.
Use `--arch amd64` for Intel. The builder checks two offline boots and
prints the installer path and checksum.

## Serial login

| Guest | ARM64 | x86_64 BIOS | x86_64 UEFI |
| --- | --- | --- | --- |
| Login with storage and IPv4 | `make system` | `make system-x86_64` | `make system-uefi` |
| Isolated login | `make multi-user` | `make multi-user-x86_64` | `make multi-user-uefi` |
| Single user | `make world` | `make world-x86_64` | `make world-uefi` |
| Compact single user | `make single-user` | `make single-user-x86_64` | `make single-user-uefi` |
| Compact shell | `make shell` | `make shell-x86_64` | `make shell-uefi` |

Use `make system ACCEL=hvf` on Apple silicon. Log in as `root` with an
empty password. At a single-user shell prompt press Return. The compact
shell runs as UID 1000 and exits with `exit 0`.

To check persistence in the system guest, run these commands, then boot
again and read `/data/history`.

```sh
ifconfig vtnet0
echo "hello from $(uname -m)" >> /data/history
sync && /sbin/reboot -pq
```

The serial system and `--system` desktop share `.local/data.raw`. This
16 MiB disk stores up to 96 entries, 64 KiB per file and 6 MiB of payload.
Set `DATA_DISK=.local/other.raw` to use a different file. With QEMU
stopped, check the disk with `python3 Tools/data-disk.py --check .local/data.raw`.

## Offline serial packages

Use `make packages ACCEL=hvf` on Apple silicon, `make packages` for
emulated ARM64 or `make packages-x86_64` for emulated Intel. Log in as
root and try the staged packages.

```sh
pkg install -y tree unzip jq
pkg check -s -a
sync && /sbin/reboot -pq
```

The serial profile stores `/usr/local`, the package database and the
cache on `.local/pkg-arm64.raw` or `.local/pkg-x86_64.raw`. Each disk
has two snapshots, 128 entries per snapshot and a 1 MiB file limit.
Check `df -i /data` before installing more. To stage a different package,
run `python3 Tools/packages.py arm64 --fetch --include zip` before boot.
Use `x86_64` for Intel.
