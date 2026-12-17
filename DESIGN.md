# From reset to the FreeBSD shell

SwiftBSD implements the 64-bit FreeBSD 15.2 user ABI in an independent
kernel. The most useful compatibility test is a serial session that runs
ordinary release binaries, observes their effects and checks exit status.
A successful login covers a small part of the ABI. In particular, the
startup script can complete with individual rc.d services skipped or failed.

## Boot and executable loading

1. On QEMU virt, the ARM64 entry sets up EL1 and Swift validates the device
   tree. On amd64 a BIOS loader or the [EFI application](Arch/uefi/README.md)
   enters the kernel at 256 MiB in long mode.
2. [Main.swift](Kernel/Main.swift) installs page tables, checks the release
   volume in full builds, starts the clock and probes the preemption timer.
3. The login image starts FreeBSD's own `/sbin/init` as PID 1 without
   arguments. Its two site files configure a read-only root, no additional
   disks and a service sequence through `mountcritlocal`. The stock
   `/etc/rc` uses `rcorder` to determine its dependencies.
   The single-user image passes `-s`. The compact demo instead
   starts a sequence of directly launched user programs.
4. [ELF.swift](Kernel/ELF.swift) checks the ELF64 machine, headers, segments
   and interpreter. [Executable.swift](Kernel/Executable.swift) coordinates
   loading the program and `/libexec/ld-elf.so.1`. The kernel validates
   segment placement and frame capacity before dropping the previous image.
   FreeBSD's runtime linker handles shared object lookup and relocation.
5. [InitialStack.swift](Kernel/InitialStack.swift) lays out arguments,
   environment, auxiliary vectors and `ps_strings` in the top one to four stack pages.
   A fresh 64-byte canary comes from the CPU random generator. A missing
   sample fails the load. The 15,616-byte budget includes pointers, strings
   and any distinct absolute executable path. Relative paths omit
   `AT_EXECPATH`. Interpreter scripts currently support `/bin/sh` only.
6. The scheduler transfers control to EL0 or ring 3. The user entry frame,
   syscall convention, TLS and signal contexts are architecture-specific.
   Kernel Swift shares a normalized register frame declared in
   [platform.h](Arch/platform.h). FreeBSD syscall errors set carry and
   return a positive errno. Unknown syscall numbers return `ENOSYS`.

## Memory layout

All ranges below are half-open. The two linker scripts reserve separate
code, read-only data and writable regions. The kernel stack occupies 2 MiB.

| Physical region or supervisor address | ARM64 | amd64 |
| --- | --- | --- |
| Kernel text | `0x40200000` | `0x10000000` |
| Page table region | `0x44000000` | `0x14000000` |
| User frame pool, 256 MiB | `0x48000000` | `0x18000000` |
| Supervisor virtual alias of active user space | `0x58000000` | `0x28000000` |
| Full release volume, up to 1 GiB | `0x80000000` | `0x40000000` |

| User virtual address | Purpose |
| --- | --- |
| `0x00200000` | Main PIE load base. Fixed executables retain their linked addresses. |
| `0x01800000` | Runtime linker load base |
| `[0x02000000, 0x07000000)` | Anonymous and private file mappings, including shared libraries |
| `0x07000000` | One read-only executable signal trampoline page |
| `[0x07e00000, 0x08000000)` | Writable, non-executable stack |

[Memory.swift](Kernel/Memory.swift) gives each process its own pair of leaf
tables. One view enforces user access. The other maps the same resident
frames into a supervisor-only, non-executable alias. A switch removes both
views, invalidates stale translations and installs the new tables. ELF
loading and copyin/copyout use the supervisor view. User buffers are
checked for range overflow and permissions on every covered page before
the kernel borrows a span. No user address is trusted as a Swift pointer.

The frame bitmap lives in kernel memory. New mappings start zeroed.
Fork makes a private copy of each resident page, honoring `INHERIT_ZERO`
for that mapping. A guard reserves virtual space without taking a frame.
An ordinary `PROT_NONE` mapping retains its contents. Only a guard accepts a
fixed replacement. Unmapping releases both the frame and the reservation.
Executable file mappings come from the read-only volume. The supervisor
table remembers which pages can execute even after protections are reduced.
Anonymous data cannot be promoted to code and code cannot be made writable
by the user. ARM64 cleans copied instructions to the point of unification
before instruction-cache invalidation.

## Scheduling and kernel ownership

There is one CPU and one user thread per process. A scheduler slot holds
the process, its saved register frame, and any blocking operation. The
kernel does not schedule while borrowing a buffer or mutating shared state.
Interrupt code saves the user context and returns to the scheduler. It never
runs the Swift allocator or filesystem. A timer can preempt a user loop.
A syscall budget also rotates runnable processes. Nice changes the budget.

Wait, select, poll, socket, pipe and terminal requests can retain the syscall frame for a
retry. A stop preserves the underlying sleep or I/O state. A parent can
observe a stop or continuation without reaping the child. Only the final
wait status releases the zombie slot. The tests use FreeBSD sh's own
`jobs` and `fg` commands. Terminal-generated group signals, job control,
signal dispositions, restart behavior and accounting are incomplete.

Swift builds use strict memory safety, warnings as errors, checked
arithmetic and fixed storage. The following boundaries require manual review.

* The raw RAM helpers in [Memory.swift](Kernel/Memory.swift) must receive
  validated addresses and lengths. Static literal buffers and the assembly
  call that runs a saved user frame also need explicit unsafe operations.
* The frame bitmap, open file table and pipe queues use
  `nonisolated(unsafe)` storage in Embedded Swift. Their exclusivity depends
  on the single-CPU execution model. SMP needs synchronization before a
  second processor can enter this code.
* The boot loaders, register save and restore paths, MMU, interrupt
  controllers, serial I/O and cache maintenance are trusted machine code.
  Compiler checking cannot establish the correctness of those contracts.

## Storage and resources

The build verifies the pinned FreeBSD release hashes. The full packer
streams the archive into a read-only SBF1 volume with a directory index,
shared inode identities for hard links, link text and original file bytes.
The boot loader checks format and length. Boot media authenticity requires
a separate trust mechanism. Compact images use a smaller SBD1 index and
a synthetic directory tree for fast tests.

The full root is read-only and ignores set-ID privilege elevation. A serial
console and a small set of device nodes populate `/dev`. A shared volatile
volume provides `/tmp`, `/var/run` and `/var/tmp`. Mount reporting counts
that capacity once under `/tmp`. All changes disappear on shutdown.

| Resource | Current ceiling |
| --- | --- |
| Processes | 17 slots, including init and unreaped children |
| User memory | 128 MiB address space per process, 65,536 physical 4 KiB frames shared across processes |
| File descriptors | 19 per process and 128 shared open descriptions |
| Pipes and Unix stream socket pairs | Four shared pairs with 16 KiB per direction |
| Temporary volume | 32 slots, up to 64 KiB per file, with directories sharing the same slots |

## Testing the boundaries

Run `make check-all` to execute the host tests and QEMU matrix serially.
`make check-vm` adds [MemoryChecks.swift](Tests/MemoryChecks.swift) to two
special kernel builds. They exercise real page tables and check frame
counts before and after fork and unmapping. Each then runs the ordinary
FreeBSD rescue binary and dynamically linked shell.

[isolation.py](Tests/isolation.py) builds disposable probes and verifies
the expected fault address, program counter and processor exception. The
regular login tests leave the release programs intact. They check both the
shell's output and the process tree, including the login parent and the
user and groups selected by PAM. Test output and generated disks stay in
`.build`.
