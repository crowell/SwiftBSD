# SwiftBSD

SwiftBSD is an experimental operating system kernel written from scratch in
Embedded Swift. Its compatibility target is the FreeBSD 15.2-RELEASE system
call ABI on arm64 and amd64.

**You can boot the entire FreeBSD base archive and log in on a serial console.**
FreeBSD's own `/sbin/init` runs as PID 1. Its `getty`, `login`, PAM modules,
shell, runtime linker and libraries come from the release without changes.
The kernel runs them in hardware user mode. No FreeBSD kernel or host syscall
proxy is involved.

Compatibility is partial. Reaching a login prompt verifies a real path
through the boot scripts and PAM. The login profile runs rc scripts through
local filesystem setup. Many other programs and services still
require missing kernel features. Keep these images in isolated test VMs.

## Boot it

On Apple silicon use the Xcode command line tools, Python 3.9+, and QEMU or
UTM with QEMU 10 frameworks. From the repository root run

```sh
Tools/bootstrap-swift-macos.sh
make test
make multi-user
```

The optional bootstrap checks the package hash and publisher signature,
then extracts Swift.org 6.4.3 privately into `.tools`. The build verifies
the pinned hashes of the official FreeBSD release archives. Downloads and
generated images stay under `.build` and out of Git.

At the serial login prompt type `root` and press Return. The fresh release
image has no password configured. The QEMU targets disable networking.
Use these commands inside the guest to explore the system and shut it down.

```sh
id
ps -axo pid,ppid,comm
freebsd-version -u
/sbin/mount
/bin/cat /etc/pwd.db | /bin/cat | /usr/bin/wc -c
mkdir -p /tmp/demo
echo swiftbsd | tr a-z A-Z > /tmp/demo/name
cat /tmp/demo/name
/sbin/reboot -pq
```

| Boot mode | ARM64 QEMU virt | amd64 BIOS | amd64 UEFI |
| --- | --- | --- | --- |
| Full base, console login | `make multi-user` | `make multi-user-x86_64` | `make multi-user-uefi` |
| Full base, single user | `make world` | `make world-x86_64` | `make world-uefi` |
| Compact, single user | `make single-user` | `make single-user-x86_64` | `make single-user-uefi` |
| Compact shell, UID 1000 | `make shell` | `make shell-x86_64` | `make shell-uefi` |

In single-user mode press Return at the shell selection prompt. In the
compact shell use `exit 0` to terminate the demo. The compact build bundles
selected release executables and their shared libraries to keep boot tests
small. The full build indexes every file in `base.txz`, including hard links
and symbolic links. The full single-user image contains just the release.
Login images add [rc.conf](Config/rc.conf) and [fstab](Config/fstab) to
configure the read-only root and stop service startup at `mountcritlocal`.
The packer refuses to replace release files. The kernel provides device nodes
in `/dev` and volatile writable storage in `/tmp`, `/var/tmp` and `/var/run`.
Changes disappear when the VM powers off.

Other build environments need GNU Make, a Swift toolchain with the
Embedded ELF standard library for both targets, Clang, LLD, llvm-objcopy,
a host Swift compiler for the tests and the QEMU system emulators. For UEFI
provide matching `OVMF_CODE` and `OVMF_VARS` when UTM is unavailable.
See [UEFI boot and Intel hardware requirements](Arch/uefi/README.md).

## Test it

| Command | Coverage |
| --- | --- |
| `make check-all` | Serial run of check, check-world, check-site, smoke-world-uefi and check-login |
| `make test` | Strict Swift host tests, ABI layouts and compact FreeBSD ELF images |
| `make check` | Host tests, compact shell and init boots on all three paths, isolation and preemption probes on both CPUs |
| `make check-vm` | Guest page tables, W^X transitions, guard reservations, fork and frame reclamation |
| `make check-site` | Verify both login volumes preserve all original payloads and add only the two local configuration files |
| `make audit-base` | Report ELF and script parser support across both releases without executing programs |
| `make check-intel` | Emulate a Broadwell CPU with the hypervisor bit hidden, then check UEFI login, sleep and ring 0 halt |
| `make check-world` | Both complete archive indexes, filesystem and ELF tests, full single-user boots on ARM64 and amd64 BIOS |
| `make smoke-world-uefi` | Full single-user boot from the GPT/FAT32 image through OVMF |
| `make check-login` | Automated fresh console login, command execution and shutdown on all three paths |

Run these suites serially. The x86 BIOS and UEFI builds share artifacts.
The login harness checks for `init → login → sh → ps` with the actual
parent PIDs, a PAM session with supplementary groups, signal handlers,
stopped jobs resumed with `fg`, timed shell reads, nested shells, a
40,960-byte pipeline through 16 KiB queues, filesystem operations, sysctl
queries and shutdown. The login tests require `rcorder` to handle the full
startup script list. The isolation
tests construct disposable binaries to probe user access to supervisor RAM,
read-only text and non-executable data. An infinite user loop verifies timer
preemption. Another probe tests two-way communication and EOF on a Unix
stream socket pair across fork. The amd64 register probe checks the signal
return path.

## Kernel design and limits

* Kernel Swift builds enable Swift 6 strict memory safety, warnings as errors,
  bounds and overflow checks, and `-no-allocations`. The kernel uses fixed
  storage, checked spans and typed syscall results. The assembly entry paths,
  firmware loader, page-table code, physical RAM access and serialized global
  storage remain trusted. See [the implementation notes](DESIGN.md).
* One CPU schedules up to 17 processes. Each process has a 128 MiB address
  space, a 2 MiB user stack and up to 19 descriptors. Fork copies resident
  pages. A 256 MiB physical frame pool backs the active processes.
* Timer preemption works on the tested QEMU TCG machines. A subset of FreeBSD
  signals, process groups, file operations, memory mappings, terminal modes,
  timekeeping, process information and resource limits is implemented.
  Local stream socket pairs support bidirectional I/O and half-close.
  Descriptor waits support `select`, `pselect`, `poll` and `ppoll`.
* Persistent disk I/O, networking, SMP, full threading, Capsicum, jails,
  kqueue, descriptor passing, complete job control and broad device support
  remain open. For example, `head` cannot start its Casper service. Calls
  outside the implemented ABI can fail with `ENOSYS`. The system is unsuitable
  for untrusted workloads or production use.
* Real Intel hardware is untested. The unsigned EFI image needs suitable
  firmware, a legacy COM1 UART, RDRAND and fixed free RAM ranges. The x86
  timer currently falls back to cooperative scheduling outside supported
  QEMU TCG configurations.
