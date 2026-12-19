# SwiftBSD

SwiftBSD is an experimental kernel written from scratch in Embedded Swift.
It boots FreeBSD 15.2-RELEASE userland in QEMU on **ARM64 and x86_64**.
FreeBSD's own `/sbin/init` runs as PID 1. Its runtime linker, libraries,
`/etc/rc`, getty, PAM, login and shell run in hardware user mode. The
kernel handles their system calls directly.

`make check-native REFERENCE_FLAGS=--fetch` tests entry to all 414 native
FreeBSD 15.2 syscall slots on both CPUs and compares the same probe
executables against stock FreeBSD. The [compatibility report](COMPATIBILITY.md)
distinguishes entry coverage, successful returns and known limitations.

## Multiple CPUs and Intel driver work

Up to four user threads can run simultaneously on separate CPUs. They
can belong to one process or to independent processes. To boot an installed
Xfce system, use the matching architecture and accelerator with a disposable
disk. The commands below permit writes to that disk.

```sh
python3 -B Tools/distribution/boot_installed.py --arch amd64 --cpus 4 --graphics --usb utm --writable SwiftBSD-amd64-ufs.raw
python3 -B Tools/distribution/boot_installed.py --arch arm64 --accel hvf --cpus 4 --graphics --usb utm --writable SwiftBSD-arm64-ufs.raw
```

On Apple silicon, [open an installed ARM64 system in UTM with HVF](Arch/uefi/BSDINSTALL.md#run-the-installed-arm64-system-in-utm-with-hvf).
For an existing UTM machine, shut it down, assign two or four virtual CPUs and boot the
updated kernel. Check `sysctl hw.ncpu kern.smp.cpus kern.smp.active`.
Older installations need a [kernel update](Arch/uefi/BSDINSTALL.md#upgrade-the-console-in-an-existing-utm-machine).
The desktop launchers also accept `--cpus 4`. The default is one.

Run `htop` or `top -P` in one terminal. In a second terminal, try this
fixed amount of user-mode work on an Xfce image with Python 3.12 installed.

```sh
for i in 1 2 3 4; do python3.12 -c 'sum(i*i for i in range(100000000))' & done
wait
```

Each CPU schedules threads and handles ordinary syscalls locally. The
scheduler respects affinity, prefers the previous CPU at equal load and
steals eligible work. Independent mutable files in memory and ready pipes
can transfer data concurrently on different CPUs. Descriptor queries and
seeks can also run under shared access to the process directory. Changes
to mappings, scheduling, native disk I/O and other exclusive operations
still serialize. Blocked pipe calls resume on their original CPU, including
when a secondary wakes CPU 0 from timed idle. One busy thread uses at most
one CPU at a time. See the [SMP results](Docs/SMP.md#step-3-measurements)
for the overlap check, coverage limits and comparisons with FreeBSD.

ARM64 uses PSCI on QEMU virt.
amd64 currently requires QEMU TCG with firmware CPU discovery and working
local APIC timers. Guests without secondary timer support expose one user CPU.

`make check-smp` runs a pinned pthread workload, mutable file and pipe
I/O and the normal thread suite on both architectures. Use `SMP_CPUS=1`
or `SMP_CPUS=2` to compare against the four-CPU default for this test.
See the [reference tests](Tools/abi/README.md)
to run the identical workload under FreeBSD. The separate
[process benchmark](Tools/abi/smp_processes.py) compares pinned and unpinned
forked workers on two and four CPUs. It checks private memory, elapsed
time, child CPU time and per-core counters against the same workload on
FreeBSD GENERIC.

The [paired syscall probes](Tools/abi/README.md) check worker fast-call
counters and the same ABI cases on stock FreeBSD.

```sh
python3 -B Tools/abi/smp_processes.py --arch arm64 --fetch
python3 -B Tools/abi/smp_processes.py --arch amd64 --fetch
```

The [sysctl inventory](Tools/abi/sysctl_coverage.md) compares names and
types from both base images with GENERIC. The installed system exposes
additional device and network entries. Check the running kernel with
`sysctl -aN | wc -l` and `sysctl hw.pagesize vm.stats.vm.v_page_size kern.cp_times`.

The optional [Intel driver source layer](Drivers/README.md) reuses
selected FreeBSD iwlwifi and drm-kmod routines. PCI matching and transport
tests work. Physical Wi-Fi, i915 accelerated rendering and loading arbitrary
FreeBSD kernel modules are unsupported.

## Install with FreeBSD bsdinstall

The [native installer](Arch/uefi/BSDINSTALL.md) creates a FreeBSD GPT disk
with a UFS2 or single-disk ZFS root for amd64 or ARM64. In QEMU, SwiftBSD
can remount the boot filesystem read/write after UEFI exits. Boot files
remain pinned. Use disposable disks. [Intel AHCI and NVMe](Arch/uefi/INTEL.md)
have passed Q35 emulation tests. Validation on physical PCs is pending.
The ZFS writer still needs periodic offline log renewal.

### Start Xfce from the same installation

Use a current [UFS installation](Arch/uefi/BSDINSTALL.md#start-xfce-in-the-same-amd64-utm-machine)
with outbound networking, a graphical console and at least a 12 GiB disk.
In UTM, leave USB input enabled on Q35. Log in as root and run

```sh
pkg install xorg xfce
startx
```

Xorg and Xfce come from FreeBSD packages. Press **Ctrl+Alt+T** for
Xfce Terminal. Logging out returns to the same console. On later boots
run `startx`. Older installations need a [kernel and startup file
update](Arch/uefi/BSDINSTALL.md#upgrade-the-console-in-an-existing-utm-machine).
See the [QEMU examples](Tools/desktop/README.md#start-xfce-from-an-installed-console)
for both CPUs. The desktop currently runs as root in a trusted test VM.

### Prebuilt desktop images

The [installed Xfce profile](Arch/uefi/BSDINSTALL.md#install-the-native-xfce-desktop)
adds Dillo, Xfce Terminal, outbound IPv4 and FreeBSD quarterly packages.
New native desktop installs keep home, the package database and installed
programs on the root filesystem. Older three-partition images keep their
own storage format. With a fresh ARM64 desktop disk on Apple silicon, run

```sh
python3 -B Tools/distribution/desktop_boot.py --arch arm64 --accel hvf SwiftBSD-arm64-ufs.raw
```

In Xfce Terminal use `mount`, `echo hello > /root/my-file` and
`pkg install -y jq`. Shut down with `/sbin/reboot -pq`, restart the same
disk, and check `cat /root/my-file` and `jq --version`.

## Install the desktop from a bootable ISO

The [ISO installation guide](Arch/uefi/INSTALL.md) covers UTM on macOS
and the QEMU tests for both architectures. Each ISO installs offline to
one blank virtual disk. Eject the CD and start the VM again to open
Xfce, Dillo and Xfce Terminal. The guest runs as root. Use a disposable VM.
This desktop ISO requires a VM.

With the desktop build prerequisites in place, build the Apple silicon
ISO and a new 32 GiB UTM machine from the repository root.

```sh
make -f Arch/uefi/Makefile iso-arm64 ACCEL=hvf
python3 Tools/distribution/utm.py arm64 SwiftBSD-arm64.utm
```

Open the VM in UTM, select
`.build/uefi/standalone/SwiftBSD-arm64-hvf.iso` in its CD drive and start it.
For x86_64 use the `iso` target, `amd64` bundle and `SwiftBSD-amd64.iso`.

## Install the QEMU desktop preview

A [standalone installer](Tools/distribution/README.md) sets up the kernel,
FreeBSD 15.2, Xfce, Xfce Terminal, Dillo and pkg in a new directory. The
installed desktop needs Python 3.9+ and QEMU. It uses a separate sparse
data disk, defaulting to 32 GiB, and runs as root inside the guest.
Use trusted inputs and a disposable environment.

To build the installer from a configured development checkout, run

```sh
python3 Tools/distribution/build.py --arch arm64 --fetch
```

Use `--arch amd64` for an Intel guest. To package a self-starting UEFI
disk instead, add `--uefi hvf` for Apple silicon or `--uefi tcg` for
emulation on either architecture. These variants need EDK2 firmware.

Add `--test` to install the new bundle in a temporary directory and
require two offline boots and a disk integrity check before saving it.
If the test host keeps QEMU or EDK2 outside the default locations,
pass `--qemu PATH`, `--code PATH` and, on amd64, `--variables PATH` to
the builder. These paths apply to the test run only.

The builder prints the installer path and SHA-256. Copy the archive
and checksum to the destination host. For example, after checking
the digest and naming the installer `SwiftBSD.pyz`, run

```sh
python3 SwiftBSD.pyz "$HOME/SwiftBSD"
"$HOME/SwiftBSD/swiftbsd" --test
"$HOME/SwiftBSD/swiftbsd"
```

The test checks two cold boots with public networking disabled. The normal
launcher enables FreeBSD quarterly over IPv4. See the
[compatibility report](COMPATIBILITY.md) before using this preview.

## Boot Xfce with a browser and terminal

On Apple silicon, install the Xcode command line tools, standalone QEMU
with Cocoa and HVF, Python 3.9 or newer, OpenSSL, curl and zstd. From this
checkout, launch a FreeBSD desktop with Dillo and Xfce Terminal already open.

```sh
python3 Tools/run.py --system --apps --bootstrap-swift --fetch
```

The first run can download a verified Swift toolchain to `.tools`, the pinned
FreeBSD base and signed-catalogue packages. After setup, use
`python3 Tools/run.py --system --apps`. Add `--arch x86_64` for the emulated
Intel guest. Include `--fetch` on the first boot of each architecture.
For a temporary guest without a NIC or disk, omit `--system`.
Use `--doctor` to check the host or `--smoke` to test headlessly with a
disposable disk. See the [desktop guide](Tools/desktop/README.md).

Try `uname -m` in Xfce Terminal and follow **About this browser** in Dillo.
Press Return in the **host** terminal to sync and shut down. Only `/data`
persists. The guest runs as root, and system mode can reach the host network.
Use trusted content only. This is an experimental OS. See the
[compatibility report and roadmap](COMPATIBILITY.md) before relying on it.

## Install from Xfce Terminal

```sh
python3 Tools/run.py --packages --apps --fetch
```

Add `--bootstrap-swift` on first setup if needed. On Apple silicon this
boots ARM64 with HVF. Add `--arch x86_64` for Intel emulation. The 6 GiB
guest runs FreeBSD rc, starts Xfce and opens Terminal and Dillo.
Package desktops use `/data/home` for the desktop user's home, browser
profiles and settings. Runtime sockets remain in `/tmp`.
The launcher should print **FreeBSD quarterly via guest HTTPS**.
In Xfce Terminal try

```sh
pkg update -f
pkg search -q '^neovim-'
pkg install -y neovim vim
nvim --version
vim --version
df -hi /data
```

**If pkg prints “Updating Local repository catalogue”**, shut down the
old Xfce guest by pressing Return in the host terminal. For the serial
profile, run `sync && /sbin/reboot -pq` in the guest. Update your checkout
and run the command above. The new interactive package desktop uses
`FreeBSD-ports` by default. It has its own persistent disk at
`.local/xfce-repo-arm64.raw` or `.local/xfce-repo-x86_64.raw`.
Use `--local` to reopen the older `.local/xfce-pkg-<arch>.raw` disk with
just the staged subset. Adding `--include zip --fetch` also selects local
mode. Stop the old VM before launching the updated desktop. For an
existing 1.5 GiB default online disk the launcher copies all intact
snapshots to a sibling ending in `.v7.raw`, then uses the copy on later
boots. The original stays untouched. Keep a backup and use one VM per disk.

The guest runs the release's pkg-static binary directly. Its FreeBSD
configuration selects quarterly mirrors over IPv4 HTTPS and authenticates
the catalogue with the guest's trusted fingerprints. Package downloads
use QEMU user networking. No host package service is involved. The host
still prepares the initial FreeBSD, Xfce and pkg image. The guest skips
kernel modules and the optional reverse file index used by `pkg rwhich`.
The temporary directory for pkg is on the package disk.

Press Return **in the host terminal** to sync and shut down. Launch
again to reuse installed software. Use `--online --smoke` for the live
test on a disposable disk. A plain `--smoke` uses staged packages only.

**Capacity and compatibility.** The [native desktop](Arch/uefi/BSDINSTALL.md)
uses the installed filesystem and grows its file table from RAM. The
separate online snapshot desktop described here uses a 16 GiB
sparse disk with two snapshots. Each holds about 7.9 GiB of data and
131,040 entries including directories, the database and cached archives.
Each nonempty file consumes at least one 64 KiB block. Check space and
entries with `df -hi /data`. The host needs room for both snapshots.

Use `--disk-gib 32` for a larger new disk (4–64 GiB). The flag leaves
existing disks at their original size. To try a fresh installation
without changing your current guest, choose a new path on the host.

```sh
python3 Tools/run.py --packages --apps --fetch --disk-gib 32 --data-disk .local/test-arm64.raw
```

Keep each disk with its CPU architecture. A custom path bypasses automatic
migration. To enlarge a stopped desktop disk, create a new copy with
`python3 Tools/data-disk.py --desktop --size-gib 32 --expand-to NEW.raw OLD.raw`
and launch with `--data-disk NEW.raw`.

To test a large install in Xfce Terminal on a clean guest, run

```sh
pkg update -f
pkg install -y firefox
pkg check -d -a -q && pkg check -s -a -q
firefox --version
```

The Firefox install test covers dependencies, hard links, service accounts
and checksums across a cold boot on both CPUs. After installing Firefox,
restart with the same disk. This opens Xfce Terminal and the guest's Firefox
on the local desktop page.

```sh
python3 Tools/run.py --packages --firefox --fetch
```

Include your original `--data-disk PATH` and `--arch` if you used them.
The launcher leaves a missing installation to the guest's package manager.
Both architectures have displayed a local page, opened a second tab and
returned to the original tab in the FreeBSD browser. ARM64 has also
rendered the FreeBSD homepage over HTTPS. Browser subprocesses can still
exhaust resources. To repeat the [desktop acceptance test](Tools/desktop/README.md)
on a disposable disk, run

```sh
python3 Tools/run.py --packages --smoke --online-firefox --firefox-gui --fetch
```

The base remains read-only. Package files can cover bundled files,
and removing those copies reveals the originals. FreeBSD service
accounts and selected state directories persist on the package disk.
Some ports require more address space, other writable paths, services
or kernel features. Package scripts run as root. Use trusted disks and
software only.

## Install FreeBSD packages in a serial guest

The `make packages` targets use only the small **Local** repository.
To install Vim, Neovim or other quarterly packages, run
[`python3 Tools/run.py --packages --apps --fetch`](#install-from-xfce-terminal)
on the host. The serial and Xfce guests have separate disks.

After the compiler setup below, the serial profile boots FreeBSD through
init, rc and login. The first build uses curl, OpenSSL and zstd to verify
the quarterly catalogue and selected archives.

| Guest | Host command | Persistent volume |
| --- | --- | --- |
| ARM64 on Apple silicon | `make packages ACCEL=hvf` | `.local/pkg-arm64.raw` |
| ARM64 under emulation | `make packages` | `.local/pkg-arm64.raw` |
| x86_64 under emulation | `make packages-x86_64` | `.local/pkg-x86_64.raw` |

Log in as `root` and try

```sh
pkg update -f
pkg install -y tree unzip jq
echo '[21,21]' | /usr/local/bin/jq add
pkg info
pkg check -s -a
/usr/local/bin/tree /usr/local/bin
/usr/local/bin/unzip -p /packages/sample.zip sample.txt
sync && /sbin/reboot -pq
```

Run the same host command again. Check `pkg info` and run the programs
without reinstalling. The package manager installs the oniguruma library
automatically for jq. Use
`pkg delete -y tree unzip jq` and `pkg autoremove -y` for removal. You can
also use `pkg add /packages/tree.pkg` to install a staged archive directly.

The unmodified FreeBSD pkg-static uses a local `file:///packages` repository.
The host builds it from authenticated FreeBSD package metadata and the
original archives. The guest can install from that subset offline. To stage
another small package and its dependencies, run
`python3 -B Tools/packages.py arm64 --fetch --include zip` on the host before
booting. Substitute `x86_64` for the Intel image. Rebuilding the image resets
the selection to the defaults plus any explicit `--include` options.

Each CPU gets its own 320 MiB sparse disk with two snapshots,
128 entries including directories, and a 1 MiB limit per file. Installing
all three examples together left two free entries on each architecture.
Check `df -i /data` and remove packages before trying others. The paths
`/usr/local`, `/data/pkgdb` and `/data/cache` persist there. The release base
remains read-only. Always sync before a quick reboot. Use a different
`PACKAGE_DISK=.local/another-arm64.raw` for a new experiment. The package
profile has no X server. Full online catalogue updates, arbitrary port
scripts, large dependencies, kernel modules and upgrades remain unverified
or unsupported. Never share a package disk between architectures.

## Boot to a FreeBSD login

On Apple silicon install Xcode command line tools and either QEMU or UTM
with its QEMU 10 frameworks. Use Python 3.9 or later. From the repository
root run

```sh
Tools/bootstrap-swift-macos.sh
make system
```

For x86_64 use `make system-x86_64` or `make system-uefi`. The optional
bootstrap verifies a Swift.org 6.4.3 package and extracts it privately
under `.tools`. The first build downloads the FreeBSD base archive for the
selected CPU and verifies its pinned SHA-256. Allow several GiB of disk
space. Subsequent boots reuse the packed image.

**Use a trusted, single-user host.** The fresh release has a passwordless
root account. VNC listens only on IPv4 loopback and has no authentication.
The networked profiles provide outbound connectivity through QEMU user
networking, including access to host loopback. They configure no inbound
port forwarding. Close the guest with `/sbin/reboot -pq` before leaving
the machine. Closing the viewer alone keeps QEMU running.

At `login:` type **root** and press Return. Try these commands at the shell.

```sh
id
ps -axo pid,ppid,comm
uname -sr
cat /var/run/os-release
ifconfig vtnet0
/rescue/ping -4 -n -c 1 10.0.2.2
df -h /data
mkdir -p /data/demo
echo "hello from $(uname -m)" >> /data/demo/history
cat /data/demo/history
```

To test persistence, shut down with `/sbin/reboot -pq`, start a different
CPU profile, log in and read `/data/demo/history` again.

## Boot performance

On Apple silicon, `make system ACCEL=hvf` uses hardware acceleration for
the ARM64 serial system. Run `python3 Tools/bench-boot.py --runs 3` to time the serial system
profile. Each run starts a new QEMU process, uses a disposable data disk
and measures host elapsed time to the first FreeBSD login prompt. Image
preparation and compilation are excluded. The full login, shell, network,
storage and shutdown checks must pass before a time is reported.

To measure a kernel change, save a known pair of TCG kernels before
editing and pass that directory to the benchmark afterwards. The runner
alternates the order of the two revisions on successive runs, boots the
same userland in both and creates a fresh disposable disk for every boot.

```sh
make .build/system.elf
make -f Arch/x86_64/Makefile .build/x86_64/System.img
mkdir .build/baseline
cp .build/system.elf .build/x86_64/System.img .build/baseline/
# After changing the kernel
python3 Tools/bench-boot.py --baseline .build/baseline --runs 3
```

On one Apple silicon host with QEMU 11.1.4 TCG, one guest CPU and 2 GiB
of RAM, the following times were measured with the same site images.

| Target | Original at `914ea24` | Optimized at `e967c45` | Serial benchmark at `e967c45` |
| --- | ---: | ---: | ---: |
| ARM64 virt | 205.21 s | 3.20 s | 3.47 s (3.06–3.99 s) |
| x86_64 BIOS | 268.88 s | 4.54 s | 4.84 s (4.33–5.42 s) |

The first two timing columns use the same launch-to-prompt probe with both
guests running concurrently. The original build was timed once, and the
optimized value is a median of three. The last column is the benchmark
script's median and range for three boots per CPU, one guest at a time.
Host load and emulator choice affect these measurements.

During the FreeBSD 15.2 syscall work, the interleaved benchmark produced
these medians and ranges on the same host configuration. Each cell covers
three verified serial boots. These timings exclude Xorg and the desktop.

| Target | Before at `cbc815f` | After at `b4bea2e` |
| --- | ---: | ---: |
| ARM64 virt | 2.95 s (2.85–2.97 s) | 2.70 s (2.67–2.81 s) |
| x86_64 BIOS | 3.98 s (3.92–4.01 s) | 3.73 s (3.64–3.73 s) |

The next 12-boot comparison interleaved the previous serial kernels
and the builds with package support available as a separate profile.
Each cell again shows three TCG boots. The ranges overlap on both CPUs.

| Target | Before at `5083845` | After at `54d6f6b` |
| --- | ---: | ---: |
| ARM64 virt | 2.81 s (2.68–2.94 s) | 2.79 s (2.79–2.86 s) |
| x86_64 BIOS | 3.72 s (3.61–3.85 s) | 3.81 s (3.69–3.91 s) |

A repeat after the tracing and package-disk changes at `c25f1e8` used
the same baseline binaries. The x86_64 median increased by 80 ms (2.2%).
The small samples do not identify a cause. The ARM64 median changed by
10 ms. Run `Tools/bench-boot.py` on the same host to compare revisions.

| Target | Before at `5083845` | After at `c25f1e8` |
| --- | ---: | ---: |
| ARM64 virt | 2.63 s (2.63–2.64 s) | 2.62 s (2.61–2.62 s) |
| x86_64 BIOS | 3.59 s (3.56–3.61 s) | 3.67 s (3.62–3.67 s) |

The next two runs compared the expanded kernel with the saved
`b0a651f` serial kernels. Each comparison used three interleaved cold
boots per target and revision with TCG, fresh disks and the same userland.

| Target | Baseline, first run | Expanded at `aaaf51d` | Baseline, repeat | Compact descriptors at `7b68549` |
| --- | ---: | ---: | ---: | ---: |
| ARM64 virt | 2.59 s | 2.63 s | 2.57 s | 2.62 s (2.60–2.63 s) |
| x86_64 BIOS | 3.60 s | 3.84 s | 3.59 s | 3.55 s (3.51–3.60 s) |

Packing the Capsicum rights reduced each descriptor from 40 to 24 bytes
and reduced the largest fixed frame in each system desktop kernel by
35 KiB. The x86_64 slowdown in the first run disappeared in the repeat.
The final ARM64 median was 50 ms above its paired baseline. Small timing
differences need more samples. These measurements stop at serial login.

After the live repository, storage and IPC changes, a 12-boot TCG run
showed median increases of 30 ms on ARM64 and 80 ms on x86_64. Each cell
covers three interleaved boots to serial login on a fresh disk.

| Target | Before at `c9a3d16` | After at `a455320` |
| --- | ---: | ---: |
| ARM64 virt | 2.59 s (2.59–2.63 s) | 2.62 s (2.61–2.62 s) |
| x86_64 BIOS | 3.56 s (3.56–3.58 s) | 3.64 s (3.62–3.68 s) |

In separate online package runs at `a588c6a`, Xfce became visible
3.65 s after QEMU launch on ARM64 with HVF and 42.23 s on x86_64 with
TCG. Refreshing the quarterly catalogue then took 4.23 s and 47.99 s
respectively. These are single observations and include network time
for the refresh. Image preparation and package installation are excluded.

The original kernel copied every resident page at each fork during rc.
The kernel now shares those pages until first write, reuses
immutable executable pages, and avoids clearing untouched stacks and heaps.
See [memory layout and fault handling](DESIGN.md#memory-layout).

## FreeBSD graphics

On an Apple silicon Mac with standalone Cocoa-enabled QEMU, run

```sh
make xfce-system ACCEL=hvf
```

This opens a local QEMU window and starts the stock FreeBSD Xfce session
on the ARM64 Swift kernel. The panel launches Mousepad, Thunar, Settings, Xfce Terminal and Dillo.
Press Enter in the launching terminal to shut down. The first boot downloads
and verifies the package set. Later boots reuse the local image.

The `xfce-system` launcher runs FreeBSD init and rc, logs in as root on
the guest serial console, then starts the Xfce session. It uses the same
persistent `/data` volume and IPv4 setup as `make system`. Save your work
under `/data`. The desktop home directory is temporary. For x86_64 use
`make xfce-system-x86_64`.

For a quick session without a network card or data disk, use
`make xfce ACCEL=hvf` or `make xfce-x86_64`. Omit `ACCEL=hvf` for ARM64
software emulation. Both launchers run as root and are intended for local
experiments with trusted inputs.
HVF accelerates the guest CPU. Xorg draws to a software framebuffer.
See [Xfce and Xorg](Tools/desktop/README.md) for the automated input test,
boot details and limitations. The smaller Xorg tests run on both CPUs.

The `desktop` targets provide a separate built-in graphical console for
testing storage, input and the shell. Connect to the QEMU VNC endpoint at
`127.0.0.1:5901` on a trusted host. Press **F1** for Terminal, **F2** for
Notes, **F3** for System or **F4** for the night palette. After login,
**Ctrl-S** in Notes saves `/data/notes.txt`.

## Choose a boot profile

| Profile | ARM64 virt | x86_64 BIOS | x86_64 UEFI |
| --- | --- | --- | --- |
| FreeBSD Xfce, rc, storage, IPv4 | `make xfce-system` or `make xfce-system ACCEL=hvf` | `make xfce-system-x86_64` | — |
| Single-user Xfce | `make xfce` or `make xfce ACCEL=hvf` | `make xfce-x86_64` | — |
| Built-in graphical console, storage, IPv4 | `make desktop` | `make desktop-x86_64` | `make desktop-uefi` |
| Serial, storage, IPv4 | `make system` | `make system-x86_64` | `make system-uefi` |
| Serial, isolated login | `make multi-user` | `make multi-user-x86_64` | `make multi-user-uefi` |
| Full base, single user | `make world` | `make world-x86_64` | `make world-uefi` |
| Compact, single user | `make single-user` | `make single-user-x86_64` | `make single-user-uefi` |
| Compact shell, UID 1000 | `make shell` | `make shell-x86_64` | `make shell-uefi` |

In single-user mode press Return at the shell selection prompt. In the
compact shell use `exit 0` to terminate the demo. `make storage` and
`make network` are independent single-user profiles for testing one
driver at a time. Both also accept the `-x86_64` target suffix.

The full image indexes every file in the original `base.txz`, including
hard links and symbolic links. Standard serial login images add only [rc.conf](Config/rc.conf),
[fstab](Config/fstab), [resolv.conf](Config/resolv.conf) and the
`/etc/motd` link to `/var/run/motd`. The packer refuses to replace any
distribution entry. FreeBSD's `rcorder` drives both phases of `/etc/rc`
through late mounts and the final date. The [site configuration](Config/rc.conf)
disables services such as sshd, cron and syslogd. Completing startup with
this configuration covers a subset of FreeBSD's service and kernel APIs.

The base stays read-only. `/tmp`, `/var/run`, `/var/tmp`, `/var/log` and
`/var/msgs` are volatile. **Only `/data` persists.** It uses a dedicated
16 MiB virtual disk in `.local/data.raw` shared by the ordinary serial and
desktop profiles. Package boots use their own larger disks. All survive
`make clean`. Run one VM per disk. Use
`--data-disk .local/other.raw` with the interactive system launcher or set
`DATA_DISK=.local/other.raw` for Make or the launcher. When QEMU has stopped,
copy the file for backup or verify it with
`python3 Tools/data-disk.py --check .local/data.raw`. Never use a physical
drive as the data disk.

Other build hosts need GNU Make, a Swift toolchain with the Embedded ELF
standard library for both targets, Clang, LLD, llvm-objcopy, a host Swift
compiler for tests and the QEMU system emulators. For x86 UEFI provide
matching `OVMF_CODE` and `OVMF_VARS` if UTM is unavailable. See
[UEFI and Intel hardware requirements](Arch/uefi/README.md).

## Test it

Run suites serially because the x86 BIOS and UEFI builds share artifacts.
Storage and desktop tests use separate disposable disks. Network tests bind
temporary services to host loopback and resolve a test name inside the guest.

| Command | Coverage |
| --- | --- |
| `make test` | Strict Swift host tests, malformed packets, ABI layouts, disk failures and notes |
| `make check` | Host tests, compact boots, memory isolation, process and preemption probes |
| `make test-local test-system-mouse` | Unix sockets, peer credentials, stream lifecycle and mouse packet handling |
| `make check-vm-full` | Real ELF text sharing, zero padding, exhausted frame budget and full single-user boots |
| `make check-storage` | Cross-CPU cold boots, 64 KiB file, permission bits, snapshot recovery and refusal of unknown media |
| `make check-network` | Stock ping, nc, local DNS, TCP streams and a checksummed HTTP download on both CPUs |
| `make check-system` | Full rc, login, job control, ifconfig, gateway ping, disk write and shutdown on both CPUs |
| `make check-threads` | Dynamically linked FreeBSD pthreads on both CPUs, including TLS, signals and timed waits |
| `make check-rctl` | Process accounting and thread denial rules with RACCT enabled in SwiftBSD and FreeBSD GENERIC on both CPUs |
| `make check-packages` | Fresh install, cold reboot, checksums, execution and deletion on both CPUs |
| `make check-packages-reference` | Stock GENERIC package and mapping tests using cached reference media from `make check-reference REFERENCE_FLAGS=--fetch` |
| `make check-abi` | FreeBSD libc probes in [Tests/abi](Tests/abi) on both CPUs |
| `make check-ipc` | Descriptor passing, directory-relative local sockets, pseudoterminal I/O, foreground signals and a real shell |
| `make check-reference REFERENCE_FLAGS=--fetch` | Run the same ABI, pthread and IPC binaries on both SwiftBSD guests and stock FreeBSD 15.2 GENERIC on both CPUs. Omit the fetch flag after caching the images. |
| `make fetch-atf && make check-atf REFERENCE_FLAGS=--fetch` | Run release ATF programs and compare each case across SwiftBSD and FreeBSD 15.2 GENERIC on both architectures. |
| `make inventory-atf` | Ask both FreeBSD guests to list every available case in the enrolled test programs. |
| `python3 -B Tools/abi/atf.py matrix` | After the ATF run and inventory, export all four results and unselected cases to `.build/reference/atf-matrix.csv`. |
| `make observe-abi` | Record native calls reached by the ABI workload and distinguish successful returns, errors and unsupported operations |
| `make check-stack` | Check fixed Swift stack frames in both desktop kernel objects |
| `make check-vm-xfce`, `make check-vm-packages` | Copy-on-write isolation across 32 regular and 64 package desktop process slots on both CPUs |
| `make check-processes` | Simultaneous forks, PID reporting, per-process alarms, exit and reuse on both package desktops and FreeBSD GENERIC |
| `make gaps-xfce ACCEL=hvf`, `make gaps-xfce-x86_64` | Trace unsupported operations in real desktop applications |
| `make check-xfce` | Stock Xfce windows, pixels, pointer and keyboard on both CPUs |
| `make check-desktop` | QMP keyboard, pointer, pixels, window dragging, shell and poweroff on both CPUs |
| `make check-notes` | Save in ARM64 Notes, cold boot the same disk on x86 and verify text in Notes and cat |
| `make smoke-system-uefi`, `make smoke-desktop-uefi` | Device-enabled x86 OVMF boots |
| `make check-site` | Compare all release entries and payload bytes before and after installing the site files |
| `make check-intel` | Emulated Broadwell with hypervisor bit hidden, UEFI login, sleep and ring 0 halt |
| `make check-all` | Core regression suite including host, compact, full base, site and isolated login tests |
| `make audit-base` | Count ELF and script parser coverage across both releases without executing programs |

## Current limits

* Kernel builds use Swift 6 strict memory safety, warnings as errors,
  checked spans, fixed storage and `-no-allocations`. Assembly, firmware,
  DMA, page tables and serialized shared state remain trusted. See
  [the design notes](DESIGN.md).
* One CPU runs up to 17 processes with 19 descriptors each in ordinary
  profiles, 32 processes in the small Xfce image and 64 in installed
  systems or the Xfce package image. Installed systems and desktop images
  allow 384 descriptors per process, share 768 open file descriptions
  and have 384 extra thread contexts. Ordinary profiles have 64 extra
  thread contexts and 256 MiB of user frames. Installed systems manage
  1,088 to 3,136 MiB of user frames on amd64 and up to 2,112 MiB on
  ARM64, depending on EFI reservations. The small Xfce image has 640 MiB
  of frames. The Xfce package image has 3,840 MiB at the launcher's
  default RAM size. On amd64, PIDs above 32 on that image need a free
  4 MiB table region each from its pool.
  Fork reserves capacity and shares pages until a write.
* The custom data filesystem has 96 file or directory slots, 64 KiB per
  file and 6 MiB of payload in ordinary boots. Package profiles use larger
  disks with separate limits. All three formats use two checksummed
  snapshots. The native bsdinstall desktop uses ordinary UFS2 or ZFS files
  after the firmware handoff. See [storage limits](Arch/uefi/BSDINSTALL.md#persistence-tests-and-limits)
  before testing. Unrestricted package compatibility is still experimental.
* IPv4 is static at `10.0.2.15/24` with gateway `10.0.2.2` and QEMU DNS
  at `10.0.2.3`. The Xfce packages profile has 32 IPv4 sockets with 32 KiB
  receive buffers. Other profiles have eight sockets with 16 KiB buffers.
  TCP clients, guest-loopback listeners, UDP and ICMP are available.
  Interface reporting is read-only. IPv6, IP fragmentation and general
  network services are unsupported.
* FreeBSD compatibility remains partial. Threads, SMP, kqueue, Capsicum,
  jails, descriptor passing, job control and device support have gaps.
  Some programs, including Casper-dependent tools, still fail. Physical
  Intel hardware has not been tested. Use QEMU for development and keep
  untrusted workloads off these images.
