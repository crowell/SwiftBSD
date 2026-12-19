# Testing SwiftBSD

Start with `make test` for the host tests. A desktop smoke test boots
the guest, checks the Xfce session, opens Dillo and Xfce Terminal, then
installs packages and verifies the disk after a cold boot.

```sh
python3 Tools/run.py --arch arm64 --accel hvf --cpus 4 --packages --apps --smoke
```

On a new macOS checkout, add `--bootstrap-swift --fetch`. The smoke test
uses a disposable disk and a local package repository. Add `--online`
to exercise FreeBSD quarterly. For amd64, use `--arch x86_64 --accel tcg`.

## Compare with FreeBSD

`make check-native REFERENCE_FLAGS=--fetch` exercises entry to the 414
native syscall slots in FreeBSD 15.2. The [compatibility report](../COMPATIBILITY.md)
distinguishes entry coverage from successful calls. See the
[ABI guide](../Tools/abi/README.md) for per-program comparisons against
GENERIC and the [sysctl inventory](../Tools/abi/sysctl_coverage.md)
for differences between kernels.

Use `make check-smp` for the threaded tests on both architectures.
On Apple silicon, `make check-smp-hvf SMP_CPUS=4` also checks for
simultaneous transfers on different CPUs. See the [SMP benchmarks](SMP.md#step-3-measurements)
for matched FreeBSD runs and the parallel build test.

## Measure boot time

`python3 Tools/bench-boot.py --runs 3` times QEMU launch to the serial
login prompt. Each boot gets a fresh disk. Login, shell, storage, network
and shutdown checks must pass. Compilation and image preparation are
outside the timed interval.

To compare a kernel change, save both TCG kernels before editing. Use a
fresh directory for each baseline. The runner alternates the order of the
two revisions and reuses the same userland.

```sh
make .build/system.elf
make -f Arch/x86_64/Makefile .build/x86_64/System.img
mkdir .build/baseline
cp .build/system.elf .build/x86_64/System.img .build/baseline/
# After changing the kernel
python3 Tools/bench-boot.py --baseline .build/baseline --runs 3
```

## Test targets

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
| `make check-network` | Stock ping, nc, local DNS, TCP streams and a checksummed HTTP download on both architectures |
| `make check-system` | Full rc, login, job control, ifconfig, gateway ping, disk write and shutdown on both architectures |
| `make check-threads` | Dynamically linked FreeBSD pthreads on both architectures, including TLS, signals and timed waits |
| `make check-rctl` | Process accounting and thread denial rules with RACCT enabled in SwiftBSD and FreeBSD GENERIC on both architectures |
| `make check-packages` | Fresh install, cold reboot, checksums, execution and deletion on both architectures |
| `make check-packages-reference` | Stock GENERIC package and mapping tests using cached reference media from `make check-reference REFERENCE_FLAGS=--fetch` |
| `make check-abi` | FreeBSD libc probes in [Tests/abi](../Tests/abi) on both architectures |
| `make check-ipc` | Descriptor passing, directory-relative local sockets, pseudoterminal I/O, foreground signals and a real shell |
| `make check-reference REFERENCE_FLAGS=--fetch` | Run the same ABI, pthread and IPC binaries on both SwiftBSD guests and stock FreeBSD 15.2 GENERIC on both architectures. Omit the fetch flag after caching the images. |
| `make fetch-atf && make check-atf REFERENCE_FLAGS=--fetch` | Run release ATF programs and compare each case across SwiftBSD and FreeBSD 15.2 GENERIC on both architectures. |
| `make inventory-atf` | Ask both FreeBSD guests to list every available case in the enrolled test programs. |
| `python3 -B Tools/abi/atf.py matrix` | After the ATF run and inventory, export all four results and unselected cases to `.build/reference/atf-matrix.csv`. |
| `make observe-abi` | Record native calls reached by the ABI workload and distinguish successful returns, errors and unsupported operations |
| `make check-stack` | Check fixed Swift stack frames in both desktop kernel objects |
| `make check-vm-xfce`, `make check-vm-packages` | Copy-on-write isolation across 32 regular and 64 package desktop process slots on both architectures |
| `make check-processes` | Simultaneous forks, PID reporting, per-process alarms, exit and reuse on both package desktops and FreeBSD GENERIC |
| `make gaps-xfce ACCEL=hvf`, `make gaps-xfce-x86_64` | Trace unsupported operations in real desktop applications |
| `make check-xfce` | Stock Xfce windows, pixels, pointer and keyboard on both architectures |
| `make check-desktop` | QMP keyboard, pointer, pixels, window dragging, shell and poweroff on both architectures |
| `make check-notes` | Save in ARM64 Notes, cold boot the same disk on x86 and verify text in Notes and cat |
| `make smoke-system-uefi`, `make smoke-desktop-uefi` | Device-enabled x86 OVMF boots |
| `make check-site` | Compare all release entries and payload bytes before and after installing the site files |
| `make check-intel` | Emulated Broadwell with hypervisor bit hidden, UEFI login, sleep and ring 0 halt |
| `make check-all` | Core regression suite including host, compact, full base, site and isolated login tests |
| `make audit-base` | Count ELF and script parser coverage across both releases without executing programs |
