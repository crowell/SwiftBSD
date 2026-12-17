# SwiftBSD

SwiftBSD is an experimental operating system kernel in Embedded Swift for
ARM64 and x86_64. The compatibility target is an unmodified FreeBSD 15.2
userland. The kernel currently runs **a subset of world** from the official
release. No FreeBSD kernel or replacement shell is involved.

## Try it

On Apple silicon, install Xcode command line tools, Python 3.9+ and QEMU
(or UTM with its QEMU 10 frameworks). From a fresh checkout run

```sh
Tools/bootstrap-swift-macos.sh
make test
make shell
```

The optional bootstrap verifies a signed Swift.org 6.4.3 package and extracts
a private toolchain under `.tools`. Elsewhere provide Swift with Embedded
ARM64 and x86_64 ELF modules, Clang, LLD and llvm-objcopy. The build downloads
the corresponding SHA-256 pinned base.txz, extracts the original rescue
binary and bundles selected executables plus their transitive libraries.
Binaries and downloads stay out of Git.

| Target | ARM64 QEMU virt | x86_64 BIOS PC |
| --- | --- | --- |
| Boot, run programs, power off | `make run` | `make run-x86_64` |
| Interactive serial shell | `make shell` | `make shell-x86_64` |
| Automated guest test | `make smoke` | `make smoke-x86_64` |

Try `echo $((6 * 7))`, `/bin/ls /`, `/bin/cat /etc/motd` and `exit 0`.
The shell is FreeBSD's stock dynamically linked `/bin/sh`. Its own
`/libexec/ld-elf.so.1` resolves libraries against a read-only RAM filesystem.
The x86_64 build produces a BIOS hard disk image under `.build/x86_64`.
Physical hardware is untested.

## Scope

The kernel boots a single CPU with separate user and supervisor page
permissions. It supports a bounded address space, anonymous and private
file mappings, ELF loading, a serial console, and a subset of the FreeBSD
syscall ABI. One child runs synchronously at a time. A parent snapshot is
restored after the child exits. Standard shell job control, concurrent
processes, persistent storage, networking, signal delivery, Capsicum and
full multi-user boot remain open work.

Kernel builds use Swift 6 strict memory safety, warnings as errors, checked
arithmetic and bounds, and `-no-allocations`. The architecture code, physical
RAM accessors, initial platform state and imported ABI are trusted. This
prototype is for trusted programs in test VMs. It is not a security boundary.

## Single-user boot

Use `make single-user` (ARM64), `make single-user-x86_64` (BIOS) or
`make single-user-uefi` (OVMF). These boot the unmodified FreeBSD
`/sbin/init -s` as PID 1. Press Return at its shell prompt. Try
`ps -axo pid,ppid,comm`, `uname -a`, `date -u` and `ls -1 /lib`.
Use `/sbin/reboot -pq` inside this guest to power off QEMU. Leaving
the single-user shell with `exit` asks init to start multi-user mode,
which is not supported yet.

The three corresponding automated tests are `make smoke-init`,
`make smoke-init-x86_64` and `make smoke-init-uefi`. Use `make isolation`
and `make isolation-x86_64` to exercise illegal user accesses in disposable
test images. See [the EFI notes](Arch/uefi/README.md) for firmware paths,
the GPT disk layout and limitations on physical machines.
