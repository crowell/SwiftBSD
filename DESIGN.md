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
   arguments. The site profile adds root mount and resolver configuration,
   `rc.conf` and the link from `/etc/motd` to `/var/run/motd`. FreeBSD
   `rcorder` drives both phases of the original `/etc/rc`, including late
   mounts, generation of `os-release` and the final date. Services such as
   sshd, cron, syslogd and automatic network configuration are disabled.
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
code, read-only data and writable regions. The kernel stack reserves 8 MiB for nested Swift frames.
`make check-stack` disassembles both desktop profiles on each CPU and
flags fixed frame reservations above 1 MiB. This catches large array copies generated
by the optimizer. It cannot establish a bound on nested call depth.

| Physical region or supervisor address | ARM64 | amd64 |
| --- | --- | --- |
| Kernel text | `0x40200000` | `0x10000000` |
| Page table region | `0x44000000` | `0x14000000` |
| Optional md1 swap, 14 MiB | `0x47200000` | `0x17200000` |
| User frame pool, 256 MiB | `0x48000000` | `0x18000000` |
| Supervisor virtual alias of active user space | `0x58000000` | `0x80000000` |
| Full release volume, up to 1 GiB | `0x80000000` | `0x40000000` |

| User virtual address | Purpose |
| --- | --- |
| `0x00200000` | Main PIE load base. Fixed executables retain their linked addresses. |
| `0x01800000` | Normal runtime linker load base |
| `0x04400000` | Alternate load base when the main image extends past 24 MiB |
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

The frame bitmap, owner counts and memory commitments live in kernel
memory. Fork shares private pages while write-protecting both views.
User stores fault on the first write. Kernel copyout validates the full
range before separating any shared pages. A single owner can restore
write access without copying. Other writers get a private 4 KiB copy.
The allocator reserves space at fork for all possible writers. Each
`INHERIT_ZERO` mapping in the child starts with zero contents.

Root can enable the dedicated RAM disk with `swapon /dev/md1` and inspect
it with `swapinfo -k`. It uses 14 MiB of the gap between the firmware map
and the frame pool, with two pages reserved for the disk label. Under
anonymous allocation pressure or `MADV_DONTNEED`, private unwired data
pages can migrate into the disk to free regular frames. The new backing
remains directly mapped with the same access protections. Raw disk opens
are disabled. Fork copies a migrated page into a new child frame. No two
mappings share a swap slot. `MADV_WILLNEED`, execution permission changes
and `swapoff /dev/md1` restore regular frames. Swapoff preflights all used
slots before moving any of them. Even forced removal fails with `ENOMEM`
if a page would be lost. There is no physical disk paging or NFS swap.

Large anonymous mappings and the unused stack share a read-only zero
page until first write. The four argument pages start private. Each lazy
page still costs one commitment, so the fault handler can allocate even
when the reported free count reaches zero. The handler invalidates the
affected user and supervisor translations and retries the instruction
within the current scheduling budget. A timer interrupt still preempts it.

Full images map complete, aligned, read-only data and code pages directly from the
read-only release volume. This lets processes share the same physical
pages of libc and the dynamic linker, including across successive execs.
A write upgrade on private read-only data preflights the full range before
replacing any direct mappings with writable copies. An inherited-zero child
receives zero backing even when its parent maps read-only release data.
Partial pages and memory beyond the end of a segment use zero-padded
private frames. This prevents a mapping from exposing neighboring data.
A guard or a new anonymous `PROT_NONE` reservation uses no frame.
Either can accept a fixed overlay. Reducing permissions on existing
memory to `PROT_NONE` preserves its contents and commitment. Unmapping
releases the frame and the reservation. The supervisor table remembers
the maximum permissions of image mappings after a protection change.
Image code stays read-only. Private anonymous scratch pages can switch
between writable and executable, with a range check before any changes
and an instruction-cache sync when publishing new code. ARM64 cleans
copied instructions to the point of unification
before instruction-cache invalidation.

## Scheduling and kernel ownership

See the [SMP migration plan](Docs/SMP.md) for the ownership changes and
acceptance tests for independent kernel execution.

Each CPU selects work, enters user mode and handles traps on its own
kernel stack. A process slot holds shared state and a handle to the
selected thread. Threads keep their frames and blocking operations in
fixed storage. A CPU binds the process and thread generations, PID, TID
and VM owner for each execution interval.

The scheduler takes exclusive access to the process directory to change
the run queues and grant a CPU a lease on a VM. A CPU can service a batch
of identity calls from a private snapshot. For live file and pipe I/O it
takes shared access to the directory, validates the caller and claims
the object. The sole CPU using a VM can also change private mappings.
These operations can overlap across CPUs. A blocking call, a conflicting
claim or a change to a shared mapping can require exclusive dispatch on
the calling CPU. CPU 0 continues to poll devices and maintain deadlines.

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
* The scheduler lends pointers to the process table and I/O queues to
  the CPU loops. These pointers must stay inside the scheduler lifetime.
  All CPUs join before the borrow ends. A lookup under a shared directory
  grant must check the process generation and the state of its VM.
* The frame allocator, open file table and pipe queues use
  `nonisolated(unsafe)` storage in Embedded Swift. Under a shared directory
  grant the frame pool and file metadata have separate locks. File and
  pipe transfers keep an object claim across the data copy. The
  [native disk path](Kernel/UFSWriteConcurrency.md) also orders cache
  changes, queue submissions and commit barriers.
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
volume provides `/tmp`, `/var/run`, `/var/log`, `/var/msgs` and `/var/tmp`.
With storage enabled, `/data` uses a separate virtio-blk disk identified
by its serial. The disk holds two checksummed snapshots. Recovery selects
the newest valid generation. The driver refuses unrelated disks.

The serial package profile uses a second format, identified by a distinct
virtio serial, sector count and on-disk magic. Each bank has 128 fixed
1 MiB slots and a 64 KiB directory. Reads and writes use at most 64 KiB
of DMA at a time. Each file has a separate validity bit for each bank.
A change invalidates both copies. A successful flush marks only its own
bank valid. A writable mapping invalidates both again at each barrier
through its last unmap. This skips unchanged payloads while preserving
both recovery points. Records include timestamps and may contain symbolic
links. A 130 MiB supervisor-only RAM window holds 2 MiB of temporary data
followed by the writable file slots. ARM64 places the window at
`0x68000000` and amd64 at `0x30000000`. The physical page allocator never
owns these pages. Other profiles do not reserve this window.

The [native Xfce desktop](Arch/uefi/BSDINSTALL.md) uses ordinary files
on the root filesystem. At startup its in-memory name index is rebuilt
from the disk. The reserved inode window contains 131,040 persistent
slots. Additional rows hold the inode, its native binding and the name
hash link together on private pages allocated before publication. A row
never crosses a page boundary. Upper indices for volatile files still map
to the inline tail. Each parent bucket's enumeration bitmap wraps after
131,072 slots and can suggest extra candidates. The directory walk still
checks the actual parent and name of every candidate. The volume geometry
and on-disk formats of older snapshot desktops remain unchanged.

The Xfce package profile keeps serial `SwiftBSD-pkg3` and the immutable
sector-zero signature. Geometry selects either the old 1.5 GiB disk
or a v7 disk of 4–64 GiB in whole GiB increments. Each half contains
a header, 131,040 directory records of 512 bytes each and a payload
area allocated in 64 KiB blocks. Directory and empty-file records need
no payload. A 16 GiB disk yields about 7.9 GiB of usable space. The host
expansion tool copies every valid generation to a new image and verifies
both banks before publishing the new path. Never expand a running VM.

The Xfce package guest reserves 16 MiB for temporary files, 640 MiB
for the v7 payload cache and 96 MiB for file metadata. The allocator
never lends these pages to user processes. The kernel validates every
live run at mount but fills the cache on demand. It checkpoints dirty data
and evicts unpinned runs under pressure. Ordinary writes above 128 MiB
can stream through the inactive bank. Switching staged files checkpoints
the first writer. The commit planner reserves the staged prefix, reuses
unchanged extents where possible and can compact into the inactive bank.
CRC checks cover each block, even when a file exceeds the entire cache.
Mappings and executable loads still require contiguous resident storage.
If a mapped file outgrows its cache run, the VM moves the existing pages
and updates every alias in the active process and forked children before
running user code again. This allows SQLite to extend the WAL index while
a database is open. Shrinking a mapped file still returns EBUSY.

Legacy desktop media retain the old bank offsets. The reader accepts
`SBSDBNK3`, its six-extent variant and the later v4–v6 records. The
legacy writer publishes v6. The expanded writer publishes `SBSDBNK7`.
A hard link names a shared inode by slot, with a 17-bit parent or
target on v7. Removing the primary name promotes a surviving link.
Lookup merges new entries and atomic file replacements with the base
under `/usr/local`. The image stays immutable. Account updates and
specific service directories use restricted overlay rules.

A v4 or later bank header records the directory prefix length in the high
32 bits of the directory checksum field. The low 32 bits hold its CRC32.
Each 512-byte record stores the first payload block at byte 48, measured
from the end of the reserved directory. The kernel streams at most 64 KiB
of directory data at once and updates the CRC as each chunk passes. A
slot index rebuilt on mount hashes parent IDs and names. Lookups compare
the exact parent and bytes of each candidate. The payload checksum
is the CRC32 of the ordered little-endian block CRC32 values. The final
partial block covers exactly the file length. The kernel invalidates both
bank copies of changed blocks and recomputes only their checksums.
Recovery rejects out-of-range or overlapping runs before publishing the
mounted directory. The v7 writer tracks which banks have each 64 KiB
directory chunk. A change invalidates the affected chunk in both banks.
An unchanged chunk contributes its saved CRC using the CRC32 concatenation
rule. A successful header flush marks the new copy reusable. Both copies
start untrusted after mount.

A file mapping pins its slot through close, unlink and fork. The kernel
checks the descriptor mode and file bounds, zeros the unused tail of a
short final page and prevents a writable alias of that page. Shrinking a
mapped file returns `EBUSY`. Shared mappings cannot execute. Executable
images from the package disk load into private pages. File changes batch
until a synchronization barrier, including fsync, synchronous msync,
sync and a reboot without RB_NOSYNC. A failed commit marks the disk failed
and leaves the previous bank available for recovery. Power loss can discard
unsynced changes. The ordinary data profile retains per-operation commits.

The network profile attaches virtio-net and configures the IPv4 address,
default route and DNS for QEMU user networking. FreeBSD programs inspect
the interface and routes with `ifconfig`, `route` and `netstat`. The
configuration is fixed. The application-facing API supports a subset of
IPv4, ICMP, UDP and TCP. There is no inbound port forwarding.

A TCP receiver keeps out-of-order bytes in unused positions of the receive
ring. A bitmap marks bytes beyond a gap, and reads and polls see only the
contiguous prefix. An early FIN waits for all preceding bytes. The normal
in-order path skips the bitmap. Each pass processes up to 16 frames and
returns their receive buffers to virtio with one notification. On a gap,
up to four ACKs per socket per pass allow a sender to retransmit before
its timer expires. The stack does not negotiate SACK or window scaling.

The X11 profile exposes the active scanout to privileged clients through
`/dev/ttyv0` and `/dev/fb0`. Mappings enforce descriptor access and NX.
The kernel leaves their supervisor aliases invalid and rejects copyin
and copyout for these ranges. The X server reads the keyboard through the video terminal
and pointer packets through `/dev/sysmouse`. Its Unix socket lives under
`/tmp/.X11-unix`. The [Xorg tests](Tools/desktop/README.md)
exercise real FreeBSD packages on a dedicated single-user image.

The Xfce kernels without package storage use 640 MiB frame pools. The ARM64 pool
starts at `0x48000000` and ends at the 256 MiB supervisor alias at
`0x70000000`. The x86_64 pool spans `[0x18000000, 0x40000000)`
with a separate virtual alias at `0x80000000`. Each kernel adds an mmap arena at `[0x0a200000, 0x10000000)` while
keeping the stack, signal trampoline and privileged device mappings in
place. The HVF link selects GICv3 and the virtual timer interrupt on PPI 27.
A polled virtio entropy queue supplies randomness when RNDR is unavailable.

The installed UFS and ZFS login kernels share 1088 MiB of frames across
all processes. The first 576 MiB sit below a 64 MiB page table area.
Another 512 MiB follow a 256 MiB window reserved for the immutable login
image. This second bank covers the copy-on-write commitments when pkg
forks to verify a repository signature. Each process
can mmap in the original 32–112 MiB range and a second 384–768 MiB range.
The second range accommodates large, contiguous package catalog buffers
without crossing the kernel or device mappings. On amd64 the kernel
accesses the low frames at their physical address plus 7 GiB and the
high frames at their physical address. On ARM64 the
frames remain identity mapped and the active user alias starts at 3 GiB.
Fork and exit scan only through the highest mapped page recorded for
the process, with a minimum of 128 MiB for the stack and executable.

The package desktop has 768 MiB of user frames below 4 GiB. It uses
up to three complete GiB starting at physical address 4 GiB. ARM64 checks
the device tree. The amd64 BIOS loader counts the banks covered by a usable
E820 record. The kernel maps them supervisor-only and non-executable.
The desktop launcher uses 6 GiB of RAM, yielding 3,840 MiB of managed
frames. A 4 GiB guest still boots with 1,792 MiB of managed frames.
The low virtual arena includes `0x18000000` through `0x3fffffff`.
The active address space has a supervisor alias at 128 GiB.
On amd64 the low 640 MiB of physical
frames are also accessible at physical address plus 7 GiB. The read-only
image starts at `0x48000000` on amd64 and `0x80000000` on ARM64.
Large anonymous PROT_NONE reservations of at least 512 MiB use the
[8,72) GiB interval. Each process can track 16 ranges. Up to 128 distinct
2 MiB slices can have page tables at once. They reuse leaf table pairs
from the unmappable gap in the low arena. Their supervisor aliases are
at [136,200) GiB. Writes, fork, unmap and protection changes use the same
frame accounting and W^X rules as the low arena.

Ordinary private anonymous heaps and thread stacks can use [72,76) GiB.
The kernel allocates pairs of user and supervisor leaf tables on demand
from a pool of 1,536 pairs. Unmapping the last page in a 2 MiB slice
returns its pair. This pool is independent of sparse reservations.
A private anonymous code cache requested with read, write and execute
permissions starts writable and non-executable. A fetch fault publishes
an RX page. A subsequent store fault switches back to RW and handles
copy-on-write before the retry. Explicit protection changes remove the
automatic switching permission. Shared files and devices never get it.

The package kernel can reuse full read-only library pages at the same
virtual address in separate processes. Every byte must match before
reuse. A writable promotion takes a private copy when another process
still owns the frame. POSIX and System V shared objects allocate one
index page per 512 data pages. Resizing charges both against the physical
frame pool before changing the object.

Each process tracks the highest installed low leaf to bound fork and exit
scans. ARM64 exposes CTR_EL0 and cache maintenance by virtual address
for userland runtimes such as LuaJIT.

A thread gets its own trap frame, TLS pointer, signal mask and wait state.
The scheduler rotates runnable threads inside each process while sharing
its page tables, descriptors and credentials. Ordinary profiles have 64
extra thread contexts. Xfce has 384. The scheduler limits peer scans
to the highest occupied slot and shrinks the range when threads exit.
When hardware timer preemption is available, the scheduler supports
SCHED_FIFO and SCHED_RR for privileged callers. It scans real-time
threads only while one exists. Higher priorities run first. Equal
priorities use arrival order, with round-robin threads rotating after
10 ms even when they make frequent system calls. Blocking and explicit
yields release the processor. Serial input wakes readers and event
waiters watching the console. Other blocked threads keep their own
deadlines and wake conditions.

A process inherits its login name across fork. A successful setlogin
updates every member of its session, while setsid keeps an independent
copy. The allocator reserves live session and process group IDs even
after the original leader exits.

The implemented libthr subset includes private waits and wakes, mutex and
reader/writer locks, condition variables, semaphores, TLS, directed signals,
suspend and wake, creation, exit and join. Process-shared locks,
robust mutexes and full directed signal semantics are incomplete.
The local transport supports credential messages and up to eight descriptors
per SCM_RIGHTS transfer, including regular files, pipes, process descriptors
and selected device descriptors. Each transfer preserves Capsicum rights
and ioctl allowlists. To avoid ownership cycles, a transferred UNIX stream
socket must be connected, separate from the transport and free of queued
controls when sent. Its peer can send more descriptors while the socket is
in transit. Closing the outer socket drains nested rights iteratively. An
empty SCM_RIGHTS array passes the payload without queuing a control.

Volatile mounts support hard
links, symbolic links, FIFOs, POSIX.1e ACLs, advisory locks, byte-range
record locks and explicit timestamp updates. A file handle for a volatile
inode carries a generation number so slot reuse invalidates stale handles.

FreeBSD inotify watches volatile files and directories. Each queued record
owns its name so that a later rename cannot alter a pending event. The
queue reserves space for an overflow marker. Watches on the read-only
release, devices and persistent storage are unsupported.

Pseudoterminal pairs have shared termios state, bounded input and output
queues and a generation number. Interrupt, stop, resize and hangup signals
are routed to the matching controlling terminal and foreground process group.
Kqueue supports descriptor, user, relative timer and process exit events.
Exit notes capture a wait status before PID reuse and can also attach to
a zombie. Reading a note leaves the child's wait status intact. Eventfd provides
shared counter and semaphore modes. ITIMER_REAL uses wall time. ITIMER_VIRTUAL
and ITIMER_PROF advance at scheduler boundaries using accumulated process
user time and total CPU time respectively. Alternate signal stacks and CPU
contexts are per thread.
Both libthr and the signal machinery run on one CPU.

The resource limits below describe the ordinary profiles. Xfce has 384
descriptors per process, 768 shared open descriptions and 192 pipe pairs.
Xfce without packages has 128 temporary entries of up to 128 KiB each and
32 process slots. Its extra leaf tables occupy MiB 33 through 47 relative
to the page table root, clear of DMA and firmware.

On the package desktop, tmpfs supports 1,536 entries. The first 128 have
128 KiB of inline storage each. Larger files and files beyond those slots
borrow contiguous blocks from the package cache when they acquire data.
Directory scans stop at the last occupied slot. ACLs belong to each inode.
Opaque extended attributes share 134 buffers allocated on first use.
Temporary files stay out of the disk
directory, snapshot and quota accounting. A live shared mapping blocks
growth beyond the inline slot. Whole private pages can borrow the inline
backing until first write. The VM reserves a frame for each borrowed page
and detaches private views only after a successful growth reservation.
Unlinked files remain pinned until their last descriptor and mapping
disappear. Cache pressure can reclaim their blocks, or evict clean
persistent files on expanded disks. On the package desktop, `statfs`
counts available cache blocks separately from free file slots. The total
can exceed the largest contiguous allocation when the cache is fragmented.

The initial main stack is 2 MiB. A process can raise `RLIMIT_STACK` up to
8 MiB. Shrinking protects the excluded pages, so growth can restore their
contents. Page locking enforces per-process and system limits. The kernel
recounts wired pages before rejecting a request that might fit after an
unmap, exit or unlock.

The package desktop has 64 process slots, including init and zombies.
The scheduler tracks timers and process descriptors with one bit per slot.
Slots above 32 initialize their 4 MiB leaf table pairs on demand. ARM64
uses dedicated RAM up to the 4 GiB boundary. On amd64 each upper slot
borrows a specific 4 MiB run at the identity-mapped end of the frame pool.
Fork skips occupied runs and returns ENOMEM if no candidate has a free run
or outstanding COW and zero-page commitments leave too few free frames.
Exit unlinks both table views before returning the frames. Unused slots
cost no frame credits.

| Resource | Current ceiling |
| --- | --- |
| Processes | 17 slots, including init and unreaped children |
| User memory | 128 MiB address space per process, 65,536 physical 4 KiB frames shared across processes |
| File descriptors | 19 per process and 128 shared open descriptions |
| Pipes and Unix stream socket pairs | Four pairs, 16 in the X11 profile. Pipes hold 16 KiB per direction. Stream sockets default to 16 KiB and allow up to 32 KiB. |
| Temporary volume | 32 slots shared by files and directories, up to 64 KiB per file |
| Event queues | 32 queues with 64 registrations each |
| Inotify | 16 instances, each with 24 watches and 32 queued records plus overflow |
| Pseudoterminals | 8 pairs, 8 KiB queues in each direction |
| Persistent data | 96 slots shared by files and directories, up to 64 KiB per file |

## Testing the boundaries

Run `make check-all` to execute the host tests and QEMU matrix serially.
`make check-vm` adds [MemoryChecks.swift](Tests/MemoryChecks.swift) to two
special kernel builds. They exercise real page tables and check frame
counts before and after fork, memory exhaustion, copyout and unmapping.
Each then runs the ordinary FreeBSD rescue binary and dynamically linked
shell. `make check-vm-full` adds the real release, checks executable page
sharing and padding, and boots the original FreeBSD single-user init.

[isolation.py](Tests/isolation.py) builds disposable probes and verifies
the expected fault address, program counter and processor exception. The
regular login tests leave the release programs intact. They check both the
shell's output and the process tree, including the login parent and the
user and groups selected by PAM. Test output and generated disks stay in
`.build`.
