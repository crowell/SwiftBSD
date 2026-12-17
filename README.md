# SwiftBSD

An experimental kernel written in Embedded Swift. The target ABI is FreeBSD 15.2.
The first ARM64 milestone boots on QEMU `virt`, parses its FDT, enables page
translation, loads the original static FreeBSD rescue executable into EL0,
and handles system calls from `/rescue/echo` and `/rescue/sh`. No FreeBSD kernel
or emulated shell is involved.

## Try it on Apple silicon

Use Xcode command line tools and QEMU (or UTM with the QEMU 10 framework).
From a fresh checkout run

```sh
Tools/bootstrap-swift-macos.sh
make test
make run
```

The optional bootstrap downloads the signed Swift.org 6.4.3 package into a
temporary directory and extracts a private compiler under `.tools`. Otherwise
provide a Swift toolchain with the Embedded ARM64 ELF standard library, Clang
and LLD on PATH. The build uses a SHA-256 pinned FreeBSD release archive and
extracts only the rescue multicall binary. Downloads and binaries stay local.

Expect `hello SwiftBSD`, shell output including `42`, two zero exit codes and
a PSCI shutdown. The compiler checks Swift 6 strict memory safety, escalates
warnings to errors and forbids implicit heap allocation in the kernel.

This is a single-core prototype for trusted test programs. It has a bounded
address space with a fixed physical backing region and a small syscall subset.
No scheduler, persistent storage, networking, dynamic linker support, signal
delivery or Capsicum yet. Unsupported calls return errors. The stack protector
sentinel is diagnostic only. Do not rely on this kernel for isolation.

Use `make shell` for an interactive serial shell (built-ins only at this
stage), then type `exit` to shut down. `make smoke` checks the user-mode
programs and sends an arithmetic command to the live shell over serial.

## Intel and AMD PCs

`make run-x86_64` builds and boots a raw BIOS disk in QEMU. `make x86_64`
builds `.build/x86_64/SwiftBSD.img` without running it. It uses the amd64
FreeBSD release, a two-stage BIOS loader, long mode, ring 3 and SYSCALL.
The Swift sources are shared with ARM64. Physical hardware is untested.
