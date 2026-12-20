# Moving ordinary syscall execution off CPU 0

## Goal and baseline

A thread pinned to CPU 3 should take its trap, execute the normal filesystem
handler and return to user mode there while CPU 0 runs an unrelated program.
Once that works, independent operations on different CPUs should overlap in
the kernel. Measure those milestones separately.

At d326bd8 the hardware already traps on the calling CPU. Scheduler.runRound
submits user contexts to SMP.run, joins all participants, and collects exits.
An ordinary worker syscall becomes cpu.pending for later dispatch by the
boot CPU. Eight short calls can remove a process from worker consideration.
Workers can answer selected queries and small reads from frozen state.
The dispatcher, VM allocator, file table and devices rely on serialization.
Existing compute scaling and worker syscall counts do not measure general
kernel concurrency.

## Current implementation

Each online user CPU selects work, enters user mode and handles its own
traps. [Step 2G](#2g-blocking-and-wakeups) adds directed wakeups and
retained I/O continuations to the independent scheduler.
[Step 3](#step-3-measurements) removes Giant. Different CPUs can handle
private VM changes and independent file and pipe transfers concurrently.
The scheduler still takes an exclusive directory grant when changing the
set of runnable tasks or the lifetime of a shared object. References to Giant in
the 2A through 2G sections describe the earlier implementation.

## FreeBSD 15.2 reference

* [Per-CPU current thread](https://github.com/freebsd/freebsd-src/blob/release/15.2.0/sys/sys/pcpu.h#L176)
  points to a [thread with its own frame, stack and arguments](https://github.com/freebsd/freebsd-src/blob/release/15.2.0/sys/sys/proc.h#L236).
  The thread references the process.
* [amd64 entry](https://github.com/freebsd/freebsd-src/blob/release/15.2.0/sys/amd64/amd64/exception.S#L525)
  and [arm64 SVC](https://github.com/freebsd/freebsd-src/blob/release/15.2.0/sys/arm64/arm64/trap.c#L197)
  use the current thread and [common dispatch](https://github.com/freebsd/freebsd-src/blob/release/15.2.0/sys/kern/subr_syscall.c#L53).
* [kern_readv](https://github.com/freebsd/freebsd-src/blob/release/15.2.0/sys/kern/sys_generic.c#L286)
  holds the file across the operation. The [vnode path](https://github.com/freebsd/freebsd-src/blob/release/15.2.0/sys/kern/vfs_vnops.c#L1647)
  coordinates shared offsets. [Sleep queues](https://github.com/freebsd/freebsd-src/blob/release/15.2.0/sys/kern/subr_sleepqueue.c#L546)
  and [ULE](https://github.com/freebsd/freebsd-src/blob/release/15.2.0/sys/kern/sched_ule.c#L268)
  let other runnable threads use the CPU.

## Implementation order and acceptance criteria

The earlier steps describe the intermediate kernels and their acceptance
tests. The shared dispatcher and global join in 2A through 2E were
temporary. The one-CPU path continues to run directly.

### 2A. CPU-local execution context

Give each online CPU a stable context. Bind the current process, thread,
VM owner and frame on entry, including CPU 0 and borrowed address spaces.
Distinguish the hardware CPU from the thread's affinity and previous CPU.
Keep kernel stack ownership explicit. Check the available stack before moving
the full Swift dispatcher onto secondary stacks. The bootstrap stacks have
128 KiB on arm64 and 512 KiB on amd64. Before enabling user jobs, 2E wires
and verifies a separate 8 MiB supervisor stack per secondary CPU. Four CPUs
use 24 MiB of additional wired RAM. The boot stack remains 8 MiB.

Exercise repeated trap and timer returns with pinned threads. Check the
executing CPU, thread identity, stack isolation and teardown after migration.

[CPUContext.swift](../Kernel/CPUContext.swift) keeps a separate context
per hardware CPU. Each CPU checks its own stack pointer at initialization,
binding and release. These samples do not bound peak stack usage. Each CPU
releases its dispatcher binding before entering a private user job.
After a successful exec the dispatcher rebinds
the thread and its new address space.

### 2B. Stable process and thread ownership

Keep one process record for descriptors, VM, credentials, signal dispositions,
membership and aggregate usage. Give every thread a stable handle and a
separate saved frame, wait state, signal mask, priority, affinity and usage.
Selection must not exchange thread identities or invalidate a live reference.
Use fixed storage, checked generations and scoped access. A Swift mutable
borrow must never overlap another borrow of the same storage. Retire handles
only after the final CPU releases them. Cover fork, exec, thread exit, the
initial thread exiting first, slot reuse, and simultaneous sibling execution.

[Scheduler.swift](../Kernel/Scheduler.swift) borrows a fixed process table
for one scheduler run. The directory excludes the current process during
its exclusive dispatch borrow. A process keeps its generation until final
reaping. Round-robin and real-time selection exchange handles. A sibling
can outlive the original thread without changing slots. Exec invalidates
the old thread generation even when the user-visible TID is unchanged.

The serial signal, FIFO and priority APIs still use fields on the selected
process. Selection saves those fields to the departing thread and restores
them from the arriving thread. Keep this projection serialized
until those APIs accept a thread directly. Only the dispatcher may
resolve handles. Workers receive frame copies and immutable identities.
The dispatcher checks the returned identities before applying results.

### 2D. Synchronization needed before independent execution

Start with acquire/release primitives and short scheduler critical sections.
Use a temporary kernel mutex (Giant) around legacy mutable state. Acquire
before taking a Swift mutable borrow. Document lock order and check ownership,
recursion and attempts to sleep with a spin lock held. Do not wait for a CPU
that needs a held lock in order to make progress. Exercise contention and
handoff from every CPU. Add finer locks as each protected object is split out.

[KernelLock.swift](../Kernel/KernelLock.swift) originally used two FIFO
ticket locks. In 2G, Giant alone serializes grants. CPU-local tickets reject
recursion and wrong-owner unlock. On arm64, a contended acquire uses
LDAXR on the owner word before WFE. The release store wakes waiters
via the exclusive monitor. On amd64, a waiter uses PAUSE. Neither
architecture may park a blocked syscall while holding Giant.

Before 2F, the boot CPU held a group of execution reservations until
the last worker returned. The exclusive handoff fixture still exercises
this constraint under `VM_CHECKS`. The production scheduler now takes
Giant independently of the user mask. Each CPU clears only its own
reservation before it queues for Giant. User execution and idle waits
run with Giant released.

`make check-vm-smp SMP_CPUS=4` forces all three APs to take waiting
tickets before the boot CPU releases Giant. Every CPU increments a shared
counter 128 times, then the test checks the total and the participant mask.
The test continues through VM checks and two userland programs on each
architecture. Repeat with one CPU to check the uncontended case.

### 2C. CPU-local address spaces

[UserSpace](../Kernel/Memory.swift) reads TTBR0_EL1 or CR3 to locate the
executing CPU's user leaf tables, supervisor alias and arm64 guard bitmap.
CPU 0 uses the boot root. Each secondary uses private upper tables
with the same kernel and device mappings. Threads sharing a VM share
the same leaves. Each window maps the full package guest sparse range
in both views. The four private directory banks use 2.125 MiB of
previously reserved RAM in the package profile.

Each secondary activates its private root under Giant, keeps it through
user entry and switches back to the idle root before releasing the
reservation. CPU 0 refreshes its boot window after a handoff. A reserved
VM includes its borrowers. Changes to the leaf tables wait for active
users of that VM. Changes to shared file views must also retire users
of affected aliases. Sparse changes update all referencing windows.
Teardown disconnects borrowed table frames before returning them to
the allocator. A generation change tells a returning CPU to retry a
stale page fault against the new translation.

[MemoryChecks.swift](../Tests/MemoryChecks.swift) makes a second CPU wait
to split a live COW mapping. It checks that the writer retried, then
reads the replacement through CPU 0's unchanged root. Other cases write,
unmap and remap the same VA in separate processes, rotate the readers,
check a shared VM mask, then destroy and reuse the same slots. The package
case also populates 24 distinct GiB regions and uses the last process slot.
Each iteration checks that the free frame count returns to its initial value.

### 2E. One syscall path

Split Scheduler.runSlice into trap decoding, syscall entry, dispatch, blocking
and return. Use the same production dispatcher on the calling CPU. Preserve
indirect arguments, jail, Capsicum, audit, tracing, signals, errors and partial
I/O. Charge actual user, kernel, interrupt and idle intervals to each CPU.
Test ordinary openat, read, write and close on a nonzero CPU with CPU 0 busy.

At 2E, [Scheduler.swift](../Kernel/Scheduler.swift) kept round selection, signal
delivery and user return in `runSlice`. The trap stub returns to a worker
that reads its hardware CPU ID. The thread keeps that ID with its saved
exit, including across a trace stop or blocked syscall. The scheduler can
change its affinity before the next user return without changing the
origin of the saved trap.

* CPU 0 joins all user jobs and commits their bounded read results. A trap
  from CPU 0 takes the direct path. A secondary trap needs a second
  mailbox operation after the join.
* CPU 0 unbinds the selected thread, hands off exclusive access to the
  scheduler, task, AIO queue and environment, and waits outside both
  locks. The pointers live only inside nested Swift borrow scopes. The
  join completes before those scopes end. The task remains outside the
  process directory throughout dispatch.
* The receiving CPU checks its hardware ID, acquires Giant, checks the
  execution identity, activates the selected VM and binds the thread.
  Both paths use `handleEntry` and `dispatchSyscall`. They share indirect
  argument handling, tracing, audit, jail and Capsicum checks, error returns
  and the existing blocking continuations. A retry uses its decoded frame
  and saved file reference. No borrowed dispatch pointer survives a wait.
* The receiving CPU unbinds, leaves its translation window and releases
  Giant before publishing its reply. CPU 0 reacquires Giant and rebinds
  the current execution, accounting for exec, thread exit and VM changes.
  The receiver charges its service time locally. CPU 0 charges the round
  trip to idle. Thread and process runtime exclude the gap between the
  round trip and service time. Low-level user entry and trap stubs remain
  inside the measured user interval.

The read-only `kern.swiftbsd.smp_dispatch` OID returns one row of 640
native-endian UInt64 counters per enabled CPU, indexed by decoded syscall
number. The common dispatcher increments the row for its hardware CPU
once per initial call, including denied requests. Worker batches and
blocked retries do not increment it. The counts are cumulative across
tasks. They establish which CPU executed a call in an isolated test,
without relying on the user's affinity mask or the CPU meter.

The 2E scheduler preferred the lowest eligible primary CPU and excluded
workers after repeated short calls. A CPU 0 spinner could advance between
file operations. It had to stop for every ordinary handler.

### 2F. Independent scheduling

[Scheduler.parallel](../Kernel/Scheduler.swift) starts one persistent
loop per CPU. The only joins in that function are at shutdown, before
the scheduler storage goes out of scope. A thread owns a stable cell with
a generation number while its CPU carries a private frame through user mode.
On return the scheduler finds the original cell even if another thread
of the process ran in the meantime. It discards retired sibling results
after exit or exec. Blocked continuations resume on the original trap CPU
and recheck affinity before returning to user mode.

[ReadyQueues](../Kernel/ReadyQueues.swift) rebuilds CPU lists under Giant
from runnable cells, keeping FIFO tickets across scans. An executing
thread cannot be picked twice. Placement counts busy CPUs and prefers
the previous CPU on ties. Idle CPUs can steal eligible work. Realtime
priority wins over locality. FIFO keeps its place through timer traps
and round-robin rotates on expiry. A secondary registers for wakeup before
releasing Giant, then parks using WFE on arm64 or HLT on amd64. CPU 0
continues polling devices and deadlines when it has no runnable work.
A single CPU uses direct dispatch without a scheduling barrier.

Each CPU publishes its user reservation in a separate atomic word.
A writer holding Giant can wait for readers to release their leases with
a release store. The writer observes that store with an acquire load.
Other address spaces can stay in user mode. This is a
wait for the next bounded trap return. The wait still delays
unrelated kernel entries queued for Giant. The same protocol protects
libthr word updates, shared semaphore aliases and changes to a child's
parent ID. A mutable fast-call snapshot is checked against Giant's next
ticket at the trap. A possible intervening writer forces regular dispatch.
A private copy that passed the check can complete while a later writer runs.

The single-user test kernel records user entry and trap times, plus start
and finish times for secondary file handlers. With multiple CPUs,
`Tests/threads.py` requires `SMP independent file dispatch`. The marker
requires a whole secondary handler interval strictly inside a CPU 0 user
interval. [MemoryChecks](../Tests/MemoryChecks.swift) also keeps a CPU 0
reservation live while a secondary changes an unrelated mapping. Neither
check requires two handlers to hold Giant at once.

### 2G. Blocking and wakeups

A failed condition check and registration in the I/O waiter bitmap both
happen under Giant. The bitmap indexes stable thread cells. A signal or
timeout can win the race with a normal wakeup, so the scheduler rechecks
the cell state. Retirement removes the registration before reusing a slot.
The waiter retries on its original trap CPU with its VM active. No Swift
borrow or kernel stack frame remains live on behalf of the sleeping call.

* Pipe traffic selects the peer endpoint and direction. Poll, select and
  kevent record their interests during the readiness scan. For direct I/O,
  the scheduler checks for data, EOF, peer shutdown or enough space to
  make progress. Writes of at most PIPE_BUF wait for the entire request.
  Regular file transfers can wake a knote tracking size or offset.
* The open description survives close and fd reuse for blocked pipe,
  eventfd, timerfd, notification, terminal and socket reads and writes.
  On interruption or exit the scheduler drops the reference. A last close
  can itself wake a peer. A signal after partial pipe progress returns the
  committed prefix, including when the handler requested SA_RESTART.
* A blocking pipe writev imports up to 1,024 descriptors into one to four
  private wired pages. Each retry skips committed bytes, including a
  partial vector. The payload stays in user memory. Completion, signal
  interruption and teardown release the descriptor pages.
* CPU 0 used to check for work after a timed sleep of up to 1 ms. Now it
  registers alongside the secondary CPUs. A remote wake sets a notice
  before SEV on arm64 or a directed LAPIC interrupt on amd64. CPU 0
  rechecks the notice while waiting for the timer. An idle amd64 CPU
  reuses the LAPIC calibration from boot.

Close, descriptor changes, network service and some device events still
cause a broader readiness scan. Several eligible readers can race for the
same data. A loser rechecks the condition under Giant and sleeps again.
The scheduler still polls devices and timeouts. This is not a conversion
of the device drivers to asynchronous completion.

[Tests/threads.c](../Tests/threads.c) observes a sleeping eventfd reader
through KERN_PROC_INC_THREAD before replacing its fd, then tests completion
and pthread cancellation separately. It drains and compares a 256 KiB + 17
byte payload for write and writev, including signal and reader-close cases.
The writev test clears the original iovecs after observing the first bytes.
A separate real-time test checks timer rearming and kevent wakeup.

## End-to-end proof

Run the same guest program on SwiftBSD and stock FreeBSD GENERIC with matched
resources and acceleration on arm64 and amd64. Use 1, 2 and 4 CPUs. Pin each
worker, vary file names, offsets and buffer sizes beyond snapshot paths,
verify file contents, and include a shared-offset case. Record hardware CPU,
TID, syscall entry, handler start/end and return. Measure wait time separately.
Require progress on a secondary CPU while CPU 0 executes user code. Check for
lost wakeups and stale mappings. Report throughput, latency and single-CPU cost.

Step 2 permits serialized protected work. For step 3, replace Giant by object
ownership and narrower locks, then require overlapping handler intervals
outside lock waits on different CPUs. Validate with pkg, parallel builds and
desktop responsiveness after that gate. A single runnable thread cannot
consume four CPUs at once. Keep benchmark images disposable.

## Step 3 measurements

### What runs concurrently

[ConcurrentIO.swift](../Kernel/ConcurrentIO.swift) replaces the assembly
mutex with a phase-fair reader/writer lock on the live process directory.
A CPU handling a trap retains its VM lease and acquires a read grant.
[Scheduler.swift](../Kernel/Scheduler.swift) checks the process generation,
execution state and access restrictions. The grant keeps the descriptor
table, mappings and underlying objects alive. Writers queue in order and
admit waiting readers together on release. Before waiting on a VM lease, a
writer cancels queued readers so they can drop their leases and retry.
[MemoryChecks.swift](../Tests/MemoryChecks.swift) exercises both handoff
and cancellation with every secondary queued.

* [Filesystem.swift](../Kernel/Filesystem.swift) handles eligible `read`,
  `write`, `pread` and `pwrite` calls on mutable in-memory files. A short
  metadata lock protects lookup, claims and completion. Each transfer
  owns one inode. The caller checks the whole user buffer and copies the
  bytes without holding the metadata lock. Separate inodes can make
  progress together. Aliases of one open description share its real offset.
* `lseek`, `fstat` and `fcntl` queries for `F_GETFD` and `F_GETFL` use
  live metadata under the same protocol. Metadata updates serialize.
* [Pipe.swift](../Kernel/Pipe.swift) claims both ends of one pair for
  eligible ready pipe and stream transfers. Other pairs can transfer
  simultaneously. If waiters are present, the normal wakeup path takes over.
* For private anonymous memory the last active translation lease can
  change mappings under a directory read grant. New leases cannot appear
  until the caller publishes both sets of page-table entries and the VM
  generation. The frame allocator has a separate ticket. Zero filling,
  page table updates and local TLB invalidation occur outside that ticket.
  A frame can be reused only after both translations are invalidated.
  The fast path covers ordinary anonymous allocations up to 4 MiB,
  first writes to the zero page and protection changes or removal of
  eligible private ranges. A sibling using the same VM, shared frames,
  executable mappings, wired pages and complex placements go through
  the original VM dispatcher.
* [Native I/O](../Kernel/UFSWriteConcurrency.md) uses an inode claim,
  a CPU-owned DMA area and a per-volume grant. On a VirtIO root, reads
  on different files overlap. UFS can issue writes to independent extents
  at the same time. UFS allocation and ZFS log appends each need an
  exclusive volume grant. Neither takes exclusive ownership of the VM.
* Scheduling, descriptor creation and teardown, blocking I/O, conflicts,
  watched files, mapped files, nonresident buffers, special device I/O
  and package snapshot extent growth can still need the directory writer.
  The writer excludes all readers. A fallback happens before committing
  an operation. A failed device operation returns its result to the caller
  without replaying a partially completed write.

### Native write performance

Single-worker times varied across runs. For this comparison the original
kernel (`882716d`) and the buffered kernel (`36bd521`) ran the same timed
loops. Each SwiftBSD build and stock FreeBSD 15.2 GENERIC ran the same
probe binary on a disposable copy of the installation. Both guests used
QEMU on ARM64 HVF, four vCPUs, 3 GiB of RAM and a VirtIO disk. The tables
give medians of five samples.
The FreeBSD column comes from the buffered kernel's pair.

Each worker writes 384 KiB to an **existing 32 KiB file**. The first
test overwrites it twelve times and calls `fsync` once. The adjacent
test covers the same range twelve times in 4 KiB steps and syncs once.
The last test calls `fsync` after each of twelve 32 KiB writes. That
requires twelve separate commits. The multi-worker tests pin processes
to separate CPUs and measure elapsed time until the last one finishes.

#### UFS2 writes

| Work per process | Workers | Before (µs) | After (µs) | FreeBSD (µs) |
|---|---:|---:|---:|---:|
| 32 KiB overwrites | 1 | 3,744 | 306 | 234 |
| 32 KiB overwrites | 2 | 4,477 | 537 | 301 |
| 32 KiB overwrites | 4 | 6,339 | 1,180 | 428 |
| Adjacent 4 KiB writes | 1 | 28,228 | 506 | 267 |
| Sync after each write | 1 | 3,908 | 2,311 | 1,152 |

#### ZFS writes

| Work per process | Workers | Before (µs) | After (µs) | FreeBSD (µs) |
|---|---:|---:|---:|---:|
| 32 KiB overwrites | 1 | 2,957 | 305 | 435 |
| 32 KiB overwrites | 2 | 5,314 | 668 | 468 |
| 32 KiB overwrites | 4 | 10,998 | 1,499 | 593 |
| Adjacent 4 KiB writes | 1 | 18,713 | 475 | 524 |
| Sync after each write | 1 | 3,078 | 2,009 | 2,249 |

The original four-reader UFS test took 1,803 µs before and 1,828 µs
after this change. The corresponding ZFS times were 5,954 and 5,609 µs.

Most of the improvement comes from combining overlapping writes before
a barrier. The [write buffering rules](../Kernel/UFSWriteConcurrency.md#write-buffering)
also explain when the kernel writes immediately. Even with a sync after
every write, both filesystems improved over the baseline. UFS still
takes twice as long as FreeBSD in that test. These figures measure
repeated writes to the same small range. They do not predict results for
growing files, package extraction or writes to physical disks.

The probe also checks that a second descriptor sees the correct bytes
after overlapping writes, that gaps retain their original contents and
that a bad source pointer leaves earlier writes intact. It covers
`fdatasync`, close, `O_SYNC`, `O_DSYNC` and changes to `O_SYNC` through
a duplicated descriptor. After a reboot GENERIC checked the four files
on each disk. UFS passed `fsck_ufs -fn`, and the
ZFS import and scrub reported zero errors. The UFS guest also installed
and verified a cached `pkg` 2.9.2 archive.

Use the [native test command](#reproduce) below with `--samples 5`.
For the earlier kernel, supply its EFI application and add
`--allow-serial-baseline`. This skips the overlap assertion and the
new sync-flag checks on both guests in that pair.

### Growing files and installing packages

The [package probe](../Tests/NativePkg.c) ran on ARM64 HVF with four vCPUs,
3 GiB of RAM and a VirtIO disk. Each sample started from separate copies of
the same prepared installation. FreeBSD 15.2 GENERIC ran the probe in a
chroot and SwiftBSD booted the installed root. Times are medians of three
runs in milliseconds. The columns pair each kernel with its FreeBSD runs.
Other builds and VM tests shared the host, so small differences can be noise.

| Filesystem and workload | SwiftBSD `6061322` | GENERIC | SwiftBSD `edd7298` | GENERIC |
|---|---:|---:|---:|---:|
| UFS2, 1 MiB in 4 KiB writes | 130.516 | 0.944 | 54.414 | 0.954 |
| UFS2, 1 MiB in 64 KiB writes | 9.677 | 0.594 | 6.941 | 0.586 |
| UFS2, five packages | 1097.090 | 149.444 | 694.364 | 159.966 |
| ZFS, 1 MiB in 4 KiB writes | 60.085 | 3.708 | 9.413 | 3.660 |
| ZFS, 1 MiB in 64 KiB writes | 7.889 | 0.770 | 5.933 | 0.593 |
| ZFS, five packages | 1025.240 | 141.697 | 680.618 | 128.065 |

File growth includes create, sequential writes, one `fsync` and close.
The package time sums two `pkg-static add` invocations per run. The first
installs pkg 2.9.2 with `-f`. The second installs figlet 2.2.5_1,
oniguruma 6.9.10_1, jq 1.8.2_1 and tree 2.3.2. Local FreeBSD archives
keep downloads and repository resolution outside the measurements.
After each SwiftBSD run GENERIC checked the cold disk with `fsck_ufs -fn`
or a ZFS import and scrub. All twelve copies passed, including byte and
append checks, `pkg-static check -s` and a jq evaluation.

#### Small writes and package extraction

On the next pass we repeated the original tests with the same hardware
settings, FreeBSD release and packages. Each row gives the median of three
runs in milliseconds on private disk clones. An additional probe on the
new kernel and its paired GENERIC guest creates a second 1 MiB file in
4 KiB writes after the installs. It uses the same sync and close sequence.
The starting kernel did not run that extra probe in the clone comparison.

| Workload | SwiftBSD `474f42e` | GENERIC | SwiftBSD `90b23d4` | GENERIC |
|---|---:|---:|---:|---:|
| UFS2, first file, 4 KiB | 62.954 | 0.949 | 42.340 | 1.070 |
| UFS2, repeat, 4 KiB | — | — | 2.381 | 0.620 |
| UFS2, 64 KiB | 10.050 | 0.589 | 1.590 | 0.601 |
| UFS2, five packages | 723.711 | 150.424 | 536.715 | 153.885 |
| ZFS, first file, 4 KiB | 8.826 | 3.508 | 5.511 | 3.669 |
| ZFS, repeat, 4 KiB | — | — | 3.455 | 1.110 |
| ZFS, 64 KiB | 5.831 | 0.577 | 3.028 | 0.590 |
| ZFS, five packages | 681.842 | 125.785 | 515.242 | 130.235 |

The new kernel [buffers up to 512 KiB per CPU](../Kernel/UFSWriteConcurrency.md)
and can read an archive without flushing an unrelated output file.
UFS combines adjacent disk writes up to 128 KiB. ZFS reuses directory
listings across unrelated edits and submits log validation reads together.
The five-package runs took 535.898–635.286 ms on UFS and 505.431–548.830 ms
on ZFS, with medians 26% and 24% lower than the starting build. Other jobs
shared the host during the baseline. The final package comparisons ran
one at a time. GENERIC checked both filesystems and verified the installed
packages on every cold disk, including the new directory mutation checks
on the final build.

The original 57× UFS result includes the first write to a freshly cloned
disk. In a diagnostic run, creating the file consumed 40.985 ms of the
44.223 ms total. Subsequent files in that boot took 2.798–3.318 ms each.
The first file and the repeat measure different costs.

To isolate the cost of a clone, we also ran both kernels on independent
UFS images created with `qemu-img convert -f raw -O raw`. Both guests
used the same copy method. Disk preparation stayed outside the timers.
These are three-run medians in milliseconds with the same guest probe
from `79a25cc` on both builds.

| UFS2 workload | SwiftBSD `474f42e` | GENERIC | SwiftBSD `90b23d4` | GENERIC |
|---|---:|---:|---:|---:|
| First file, 4 KiB | 12.256 | 0.884 | 3.104 | 0.872 |
| Repeat, 4 KiB | 7.069 | 0.620 | 2.090 | 0.600 |
| 64 KiB | 6.463 | 0.633 | 1.453 | 0.617 |
| Five packages | 559.758 | 131.553 | 496.829 | 125.153 |

On independent raw disks, SwiftBSD cut the first-file time by 75%,
the repeat by 70% and install time by 11%. The new kernel took 3.6×
as long as GENERIC on the first file and 3.5× on the repeat. On a clone
the corresponding ratios were 39.6× and 3.8×. The two guests reach the
probe through different mount and startup paths. The timings include the first device
write if it occurs during the probe. They cannot predict first-write
latency on a physical drive.

To reproduce, use the [native test command](#reproduce) with
`--probe-mode pkg --samples 3 --package-dir /path/to/cache` in place of
`--probe-mode smp --samples 3`. Supply the five FreeBSD 15 aarch64 archives
named `pkg.pkg`, `figlet.pkg`, `oniguruma.pkg`, `jq.pkg` and `tree.pkg`.
Use a fresh installed image for each filesystem. Add `--materialize`
for the independent raw copies. The default on macOS uses `cp -c`
for the three-run comparison.

### Native I/O and private mappings

These earlier results measure the first parallel I/O implementation,
before [write buffering](#native-write-performance).

[NativeSMP.c](../Tests/NativeSMP.c) runs under FreeBSD 15.2 GENERIC and
SwiftBSD on a disposable copy of the same installed root. Each guest has
four ARM64 CPUs, 3 GiB of RAM, VirtIO storage and HVF acceleration. Each
worker is a process pinned to its own CPU. A pipe releases all workers
after setup. Times cover the earliest start to the last finish, including
the final file sync. Each cell is the median of three runs. More workers
do proportionally more work.

Each process alternates read-only and read/write protection 128 times on
256 KiB, then maps, touches and unmaps 256 KiB 128 times in a separate
phase. The read phase checks all bytes of 128 reads of the same 32 KiB.
The write phase overwrites that range 12 times and calls `fsync`.
In the mixed phase even workers read and odd workers change protections.
With one worker that phase is a second read test. These are small hot
working sets. Results include cache behavior and the two kernels' different
write policies. SwiftBSD flushes each UFS commit group, even before the
application calls `fsync`.

#### UFS2

| Work per process | Workers | Before (µs) | After (µs) | FreeBSD (µs) |
|---|---:|---:|---:|---:|
| Protection changes | 1 | 832 | 316 | 85 |
| Protection changes | 2 | 2,078 | 451 | 133 |
| Protection changes | 4 | 4,181 | 660 | 106 |
| Map, touch, unmap | 1 | 1,052 | 504 | 231 |
| Map, touch, unmap | 2 | 2,802 | 793 | 280 |
| Map, touch, unmap | 4 | 5,768 | 1,568 | 386 |
| Read and verify | 1 | 1,651 | 1,401 | 1,945 |
| Read and verify | 2 | 1,982 | 1,505 | 2,035 |
| Read and verify | 4 | 3,500 | 1,834 | 2,083 |
| Overwrite and sync | 1 | 4,036 | 4,578 | 280 |
| Overwrite and sync | 2 | 7,383 | 5,205 | 329 |
| Overwrite and sync | 4 | 15,173 | 6,296 | 461 |
| Reads and protection changes | 1 | 1,651 | 1,384 | 1,968 |
| Reads and protection changes | 2 | 2,305 | 1,516 | 1,985 |
| Reads and protection changes | 4 | 3,972 | 1,748 | 2,042 |

#### ZFS

| Work per process | Workers | Before (µs) | After (µs) | FreeBSD (µs) |
|---|---:|---:|---:|---:|
| Read and verify | 1 | 21,411 | 5,892 | 2,050 |
| Read and verify | 2 | 42,752 | 6,008 | 2,070 |
| Read and verify | 4 | 85,090 | 6,513 | 2,109 |
| Overwrite and sync | 1 | 3,249 | 3,588 | 462 |
| Overwrite and sync | 2 | 6,731 | 6,721 | 482 |
| Overwrite and sync | 4 | 13,420 | 12,770 | 544 |
| Reads and protection changes | 1 | 26,742 | 6,203 | 2,043 |
| Reads and protection changes | 2 | 27,793 | 6,269 | 2,055 |
| Reads and protection changes | 4 | 54,092 | 6,599 | 2,081 |

The baseline was `bf02f4f`. The new measurements used `3684b47`.
FreeBSD ran the same ELF as SwiftBSD within each pair. The baseline used
`--allow-serial-baseline` to omit the new diagnostic assertion. The timed
loops stayed the same. Outside those loops the probe checks offsets,
partial writes, growth, truncation and fork isolation. The final run also
checks `O_APPEND` with both `write` and `pwrite`, and `fdatasync`.

For four UFS writers the median fell from 15.17 to 6.30 ms. One writer
took 4.58 ms, up from 4.04 ms. The single-writer samples were 4.58, 5.32
and 4.41 ms. Grouping helps concurrent writers but a lone writer still
pays for each commit. GENERIC completed the four-writer test in 0.46 ms.

ZFS reads scaled to four workers in 6.51 ms, up from 5.89 ms for one
worker. The pool still commits log writes in order. One writer took
3.59 ms, up from 3.25 ms on the baseline. Four writers took 12.77 ms,
roughly 23 times as long as GENERIC.

A final FreeBSD boot checked all four SwiftBSD byte patterns on each
filesystem. UFS passed `fsck_ufs -fn`. FreeBSD also found the package
database after SwiftBSD installed and verified the cached `pkg` 2.9.2
archive. FreeBSD imported the ZFS pool and finished a scrub with zero
errors.

`kern.swiftbsd.smp_overlap` reports observations since boot. Bit values 1,
2 and 4 indicate overlapping page-table edits, outstanding read requests
and outstanding write requests respectively. Value 8 records a VM edit
overlapping native I/O and 16 records overlapping file reads, including
cache hits. UFS returned 31 and ZFS returned 27. Outstanding requests
measure software submission through reaping. They do not measure parallel
execution inside a physical drive.

#### Reproduce

Build the native login EFI application, then pass an installed ARM64 raw
image to the harness. It works on a private copy and replaces the loader
only on that copy. Add `--pkg-archive /path/to/pkg.pkg` for the UFS package check.
For ZFS use `--fs zfs` with a ZFS installation. After the GENERIC timing
run FreeBSD reimports the copy to seed a small log head before SwiftBSD
boots.

```sh
make -f Arch/uefi/Makefile native-arm64-efi NATIVE_LOGIN=1 ACCEL=hvf
python3 Tests/native_pread.py --arch arm64 --fs ufs --accel hvf --cpus 4 \
  --app .build/uefi/NativeLoginARM64-hvf/EFI/BOOT/BOOTAA64.EFI \
  --probe-mode smp --samples 3 /path/to/installed-ufs.raw
```

For the separate [tiny UFS read test](../Tests/NativePread.c), replace
`--probe-mode smp --samples 3` with `--probe-mode pread --core-only`.
On the baseline, four pinned readers completed 10,000 one-byte reads each
in 341 ms but failed the per-CPU fast-call assertion. With disk-based
invalidation they took 2.54 ms in one run. Each secondary recorded at
least 9,990 fast calls. Concurrent writes, shared mapping visibility,
capability checks and descriptor reuse passed. This test mode omits the
known issue with renaming over an open file.

### ARM64 HVF results

Compared 2G (`3a212ca`), step 3 (`f4e3d6e`) and stock FreeBSD
15.2-RELEASE GENERIC on the same host. Each boot used QEMU virt, GICv3,
host CPU, HVF, 2 GiB of RAM and the same [SMP](../Tests/smp.c) and
[pthread](../Tests/threads.c) binaries. SwiftBSD results are medians
from seven alternating pairs of boots per CPU count. GENERIC results
are medians of three boots per CPU count with tmpfs mounted on /tmp.
Boot devices, VM implementations and filesystem semantics differ.
These small warm-memory tests do not predict disk or installation speed.

Each CPU runs 128 iterations on its own file, varying the starting offset
by 0 to 30 bytes, overwriting through the end of the 48 KiB file, then
reading and comparing the full file. The pipe test runs 128 checked
3,073-byte write/read pairs per CPU, including ring wraparound. Elapsed
time spans the first start through the last finish. Lower is better.
Four CPUs do four times the work of one.

| Workload | CPUs | 2G µs | Step 3 µs | GENERIC µs |
|---|---:|---:|---:|---:|
| Mutable files | 1 | 1,775 | 440 | 3,254 |
| Mutable files | 2 | 4,320 | 610 | 3,256 |
| Mutable files | 4 | 9,165 | 679 | 4,001 |
| Independent pipes | 1 | 292 | 126 | 226 |
| Independent pipes | 2 | 1,574 | 161 | 226 |
| Independent pipes | 4 | 3,338 | 315 | 269 |

With four workers, file throughput was 13.5× the 2G result. Faster bulk
copies contributed even at one CPU. Holding the new kernel constant,
four CPUs delivered 2.59× the file throughput and 1.60× the pipe throughput
of one CPU. The single-user HVF test requires intersecting intervals from
two CPUs copying distinct mutable inodes. It timestamps after reservation
and before requesting the completion lock. It also verifies 40 distinct
257-byte records per worker written through duplicated descriptors,
including the final shared offset. Stock FreeBSD checks the same data.
The optional UFS memory disk on GENERIC measured 4,120 µs for files and
293 µs for pipes at four CPUs across three boots.

The file loop uses a single pinned caller for 64 iterations of open,
8 KiB write, seek, read, close and byte comparison. The pipe round trip
uses 128 one-byte exchanges between CPU 0 and the last CPU. Values are
medians of per-boot mean latencies, in microseconds.

| Operation | CPUs | 2G µs | Step 3 µs | GENERIC µs |
|---|---:|---:|---:|---:|
| File loop on CPU 0 | 1 | 4.63 | 2.95 | 1.43 |
| File loop on CPU 0 | 4 | 8.96 | 5.16 | 1.73 |
| File loop on CPU 3 | 4 | 16.05 | 10.16 | 1.68 |
| Pipe round trip | 1 | 5.84 | 5.95 | 0.85 |
| Pipe round trip | 4 | 16.07 | 5.86 | 13.43 |

Small file operations remain slower on secondary CPUs. Single-CPU pipe
round trips rose by 0.11 µs. The timings include scheduling, checks and
user code, and measure neither lock wait time nor syscall cost in isolation.

The independent process benchmark on the four-CPU guest at `b8aee8e`
took 150.6 ms with one unpinned worker and 40.8 ms with four. GENERIC
took 166.6 and 44.3 ms. Both reached mask 0xf. Aggregate child user time
divided by wall time reached 3.92 and 3.94 respectively.

### Reproduction and desktop checks

```sh
for n in 1 2 4; do
    make check-smp-hvf SMP_CPUS="$n" || exit 1
    python3 -B Tools/abi/smp_reference.py --arch arm64 --accel hvf --cpus "$n" --tmpfs --fetch || exit 1
done
python3 -B Tools/abi/smp_processes.py --arch arm64 --accel hvf --cpus 1 2 4
make .build/xfce-packages-hvf.elf
python3 -B Tools/abi/smp_build.py --accel hvf --cpus 4
python3 -B Tools/desktop/smoke.py arm64 --packages --apps --cpus 4 --accel hvf --kernel .build/xfce-packages-hvf.elf
```

To measure 2G, use its kernel with the step 3 guest image and omit the
new overlap assertion from the host harness. The same C checks apply.

The small single-user kernel has four pipe pairs and lacks enough mapping
space for the release LLVM library. The parallel build check boots the
desktop package kernel with the base image and a temporary disk, then uses
/data for executable output. FreeBSD make and Clang compiled, linked, ran
and incrementally rebuilt the test at one, two and four CPUs. In a separate
four-CPU desktop smoke run, Xfce appeared in 10.10 s and Dillo and Terminal
were both open at 12.54 s. The guest installed tree and jq from the local
test repository and verified the package disk after a cold boot.

## 2G measurements

Compared the merged 2F kernel at `7fb1dfb` with 2G at `5f4f276` and
FreeBSD 15.2-RELEASE GENERIC. Each pair used the same SMP executable,
2 GiB of RAM, vCPU count, accelerator and CPU flags. QEMU machine types,
boot devices and filesystems differ. The desktop VM stayed open during
testing. Some reference boots overlapped other host work. Treat the
timings as local measurements.

### Pipe latency

[Tests/smp.c](../Tests/smp.c) pins the parent to CPU 0 and the child to
the last CPU. After a warmup, it times 128 request and reply exchanges
on two pipes. Both sides verify every byte. Numbers are microseconds
per round trip, including scheduling and four I/O calls. Lower is better.

| Guest | CPUs | 2F | 2G | GENERIC |
| --- | ---: | ---: | ---: | ---: |
| arm64 HVF | 1 | 6.48 | 5.83 | 0.91 |
| arm64 HVF | 2 | 1264.36 | 16.93 | 11.80 |
| arm64 HVF | 4 | 1258.22 | 16.64 | 11.70 |
| arm64 TCG | 1 | 158.56 | 154.48 | 55.99 |
| arm64 TCG | 2 | 1499.60 | 274.07 | 91.45 |
| arm64 TCG | 4 | 1552.69 | 276.60 | 104.55 |
| amd64 TCG | 1 | 176.57 | 157.12 | 35.77 |
| amd64 TCG | 2 | 2105.85 | 332.27 | 47.27 |
| amd64 TCG | 4 | 2122.00 | 339.64 | 46.48 |

Both latency tables use the median of three SwiftBSD boot means at four
CPUs under TCG and nine interleaved boot means per SwiftBSD build at
four CPUs under HVF. The other cells use one boot each. The long delay
on 2F appeared when the reply had to wake a different CPU. Making CPU 0
interruptible during timed idle and directing wakeups to eligible CPUs
removed most of that delay. These numbers include all changes since 2F.

### CPU 0 file regression

Microseconds per iteration of the same 64-iteration mutable file loop
described below. Each cell gives CPU 0 followed by CPU 3. The two
callers run at different times.

| Four CPUs | 2F rerun | 2G | GENERIC |
| --- | ---: | ---: | ---: |
| arm64 HVF | 8.39 / 17.22 | 8.98 / 16.19 | 2.28 / 2.36 |
| arm64 TCG | 295.91 / 404.03 | 199.00 / 304.08 | 83.58 / 74.20 |
| amd64 TCG | 251.06 / 359.48 | 243.31 / 330.94 | 125.52 / 118.47 |

CPU 0 improved on TCG in this sample, with a small change on amd64.
At one CPU, the 2G file loop took 4.83, 139.02 and 134.40 microseconds
in table order. The four-CPU HVF regression remains. Rotating three
builds through nine boots each gave 8.39 µs for 2F, 9.57 µs at
`d3a4a56` with the separate scheduler lock removed, and 8.98 µs with
the ARM exclusive monitor handoff. The final HVF result was about 7%
slower than the matched 2F run. A separate three-boot series measured
8.35 and 9.51 µs for 2F and 2G. The original 2F baseline below was
slower than either rerun. Idle wake latency and the cost of reentering
the kernel on a busy CPU are distinct. Ordinary calls still pass through
the per-CPU loop, translation lease and Giant on each user return.

### Idle readers and regression checks

[The pipe wakeup test](../Tools/abi/pipe_wakeup.py) exchanges 3,000
messages while two other readers sleep on unrelated pipes. This test
uses unpinned processes. Each reader must finish when its own data
arrives. A single four-CPU run per guest gave the following round trips
per second. Higher is better. The last column is the sum of both idle
readers' voluntary switches, including startup and teardown.

| Guest | 2F | 2G | GENERIC | Switches 2F / 2G / GENERIC |
| --- | ---: | ---: | ---: | ---: |
| arm64 HVF | 793 | 55,839 | 199,362 | 9 / 2 / 4 |
| arm64 TCG | 608 | 4,006 | 9,503 | 6 / 2 / 6 |
| amd64 TCG | 481 | 2,618 | 26,436 | 5 / 2 / 2 |

The SMP and pthread probes passed at 1, 2 and 4 CPUs on both kernels
in all three configurations. SwiftBSD also passed the base and package
VM checks at these CPU counts, the host tests, the fixed stack check and
99 single-CPU ABI probes on each architecture. The largest individual
fixed frame was 912,576 bytes. Four-CPU package kernels passed the SMP
and pthread probes at multiuser login with 4 GiB and disposable volumes.
These runs did not test Xfce interaction or physical hardware.

Use the [SMP commands](#reproducing-the-2e-through-2g-checks) and the
following for the idle readers. The HVF run requires Apple silicon.

```sh
python3 -B Tools/abi/pipe_wakeup.py --arch arm64 --accel tcg --cpus 4
python3 -B Tools/abi/pipe_wakeup.py --arch amd64 --accel tcg --cpus 4
python3 -B Tools/abi/pipe_wakeup.py --arch arm64 --accel hvf --cpus 4 --log-dir .build/pipe-hvf
```

## 2F measurements

At `35e8812` the SMP program passed at 1, 2 and 4 CPUs on SwiftBSD
and FreeBSD 15.2-RELEASE GENERIC in QEMU. Both kernels ran the same
FreeBSD ELF for each architecture, with 2 GiB and the same CPU count
and acceleration within each pair. ARM64 ran under both HVF and TCG.
amd64 ran under TCG. The boot devices and in-memory filesystems differ.

### Compute scaling

Pinned processes divide a fixed amount of arithmetic. Each cell gives
elapsed milliseconds for SwiftBSD / FreeBSD. These are separate single
runs per configuration. Some host work overlapped. Both kernels used
all four CPUs in the pinned four-worker case with zero observed migrations.
The unpinned workload also covered all four CPUs.

| Guest | 1 CPU, 1 worker | 2 CPUs, 2 workers | 4 CPUs, 4 workers |
| --- | ---: | ---: | ---: |
| arm64 HVF | 159.4 / 156.6 | 83.4 / 86.3 | 48.6 / 43.3 |
| arm64 TCG | 1339.4 / 1302.9 | 697.5 / 681.9 | 411.6 / 369.4 |
| amd64 TCG | 3304.6 / 3294.1 | 1690.2 / 1706.5 | 877.9 / 902.7 |

### File latency

The CPU 0 spinner has exited for this test. One caller runs 64 warm
iterations of open, 8 KiB write, seek, 8 KiB read, close and byte
comparison on a mutable file. Times are microseconds per iteration.
The 2F column uses the median of three boot means. The FreeBSD column
uses one boot mean. The final tests ran sequentially. The older 2E
baseline below was a single sample under different host load.

| Four CPUs | 2E CPU 0 / 3 | 2F CPU 0 / 3 | GENERIC CPU 0 / 3 |
| --- | ---: | ---: | ---: |
| arm64 HVF | 7.60 / 50.22 | 12.07 / 20.17 | 2.07 / 2.10 |
| arm64 TCG | 207.25 / 684.36 | 346.52 / 443.38 | 71.47 / 71.38 |
| amd64 TCG | 198.62 / 648.58 | 256.90 / 374.87 | 133.06 / 165.13 |

CPU 3 improved on all three configurations. CPU 0 regressed across the
same comparisons. On a single CPU, the 2F direct path measured 5.16,
135.70 and 145.26 microseconds respectively. These timings include VM
and scheduling costs. They do not isolate lock wait time.

### Syscalls and regression checks

The scalar and clock tests passed with `--require-fast` at 1 and 4
CPUs on both architectures under TCG. In the direct identity loop,
four workers made 480,000 getpid/getppid calls. SwiftBSD and GENERIC
took 7.796 and 1.537 seconds on arm64, 3.226 and 0.075 seconds on
amd64. These single samples overlapped other host work. This workload
includes bounded fast calls. Ordinary mutable handlers still serialize.

* Both architectures passed the 99 single-CPU ABI probes, along with
  a separate four-CPU orphan test and 11 probes pinned to CPU 3.
* All three configurations passed the base and package VM tests at
  1, 2 and 4 CPUs. The four-CPU package kernels reached multiuser login
  with 4 GiB and a disposable probe volume and passed the file, pipe and
  pthread tests. These runs did not start Xfce or use an installed disk.
* The largest fixed stack frame measured 912,576 bytes. The size of an
  individual frame does not establish peak stack depth.

Use the commands below for the SMP program, VM tests and ABI checks.
For the additional measurements, run the following from a built tree
with cached release media. Add `--fetch` on first use.

```sh
for arch in arm64 amd64; do
    python3 -B Tools/abi/smp_processes.py --arch "$arch" --cpus 1 2 4 --accel tcg || exit 1
    python3 -B Tools/abi/smp_syscalls.py --arch "$arch" --cpus 1 4 --require-fast || exit 1
done
for n in 1 2 4; do
    make check-smp-hvf SMP_CPUS="$n" || exit 1
    python3 -B Tools/abi/smp_reference.py --arch arm64 --accel hvf --cpus "$n" || exit 1
done
python3 -B Tools/abi/smp_processes.py --arch arm64 --accel hvf --cpus 1 2 4 --log-dir .build/smp-hvf
```

## Reproducing the 2E through 2G checks

Run from the SwiftBSD repository. The stock runner boots a disposable
FreeBSD 15.2-RELEASE GENERIC guest with the same compiled probe from the
SwiftBSD test image. Add `--fetch` for the first run without cached media.

```sh
for n in 1 2 4; do
    make check-smp SMP_CPUS="$n" || exit 1
    for arch in arm64 amd64; do
        python3 -B Tools/abi/smp_reference.py --arch "$arch" --accel tcg --cpus "$n" || exit 1
    done
done
make check-abi check-stack
make check-vm-smp check-vm-smp-packages SMP_CPUS=4
for arch in arm64 amd64; do
    python3 -B Tools/abi/reference.py "$arch" --accel tcg --only \
        auditid capsicum fexecve jails procdesc processfork scheduling \
        sigwait spawn thrcreate traceme utrace || exit 1
done
```

On Apple silicon, also run the four-CPU pair with HVF.

```sh
make check-smp-hvf SMP_CPUS=4
python3 -B Tools/abi/smp_reference.py --arch arm64 --accel hvf --cpus 4
```

The kernel at 8e43c97 and the [SMP probe](../Tests/smp.c) at e5d2fdc
passed the 1, 2 and 4 CPU TCG comparisons on both architectures and the
four-CPU arm64 HVF comparison. In a separate four-CPU run, the package
kernels booted to multiuser login with the test volume and passed the
file, pipe and pthread checks on all three configurations. These runs
used the desktop kernel without starting Xfce.

* Each caller pins in turn to every CPU. With two or more CPUs, a second
  thread pinned to CPU 0 stays runnable. The probe checks its progress,
  indirect openat and read, writes larger than 8 KiB, duplicated file
  offsets, contents, EOF, Capsicum denial and EBADF. SwiftBSD must report
  new ordinary entries for openat, write, read and close on the selected CPU.
* The last CPU issues one blocking 256 KiB pipe write. A child pinned to
  CPU 0 drains and checks every byte through EOF. SwiftBSD must count
  exactly one new write on the caller, including across partial transfers.
* All 99 SwiftBSD ABI probes passed per architecture. The 12 listed above
  passed on both stock guests. A separate SwiftBSD run of those probes
  except scheduling under `cpuset -l 3` also passed on both architectures.
  The four-CPU VM checks covered the base and package layouts. The largest
  static frame in the desktop objects was 912,576 bytes. Static frame sizes
  do not bound cumulative stack depth.

The final loop runs after the spinner exits. Each value is one guest's
mean over 64 warm iterations in microseconds, lower is better. Each
iteration opens a mutable file, writes 8 KiB, seeks, reads 8 KiB, closes
and compares the bytes. Both kernels used four vCPUs, 2 GiB and matching
CPU flags within each pair. The boot devices, machine setup and in-memory
filesystems differ. Host work overlapped some runs.

| Guest | SwiftBSD CPU 0 | SwiftBSD CPU 3 | GENERIC CPU 0 | GENERIC CPU 3 |
| --- | ---: | ---: | ---: | ---: |
| arm64 HVF | 7.60 | 50.22 | 2.07 | 1.96 |
| arm64 TCG | 207.25 | 684.36 | 71.25 | 65.78 |
| amd64 TCG | 198.62 | 648.58 | 129.09 | 121.61 |

The 2F table uses these SwiftBSD values as a latency baseline. It includes scheduler, VM, filesystem
and user costs. It does not isolate mailbox time or measure concurrent
handler throughput. In particular, CPU 3 is substantially slower than
CPU 0 on SwiftBSD even with no competing work.

## Reproducing the 2D and 2C checks

Run the TCG tests on both architectures. Add `--fetch` on the first
reference run if the FreeBSD mini-memstick is absent.

```sh
for n in 1 2 4; do
    make check-smp check-vm-smp check-vm-smp-packages SMP_CPUS="$n" || exit 1
done
for arch in arm64 amd64; do
    python3 -B Tools/abi/smp_processes.py --arch "$arch" --accel tcg --cpus 1 2 4 || exit 1
done
```

On Apple silicon, run the same probes with GICv3 and VirtIO RNG.
Use a separate output directory to keep the TCG measurements.

```sh
for n in 1 2 4; do
    make check-smp-hvf SMP_CPUS="$n" || exit 1
done
python3 -B Tools/abi/smp_processes.py --arch arm64 --accel hvf --cpus 1 2 4 \
    --log-dir .build/smp-hvf
```

With the kernel at 35a11c7, the thread lifetime and pthread probes,
ordinary VM checks and package VM checks passed on arm64 TCG, amd64 TCG
and arm64 HVF with 1, 2 and 4 CPUs. Each VM check also ran two FreeBSD
programs after the memory tests. The package test exercises the desktop
memory layout without attaching a data disk or starting Xfce.

The [fork probe](../Tests/smp-processes.c) ran on both SwiftBSD and
FreeBSD 15.2-RELEASE GENERIC. The runner used the same probe binary,
2 GiB RAM, CPU count, CPU model flags and accelerator within each pair.
Boot devices and machine configurations differ. All pinned workers stayed
on their CPUs. Both pinned and unpinned cases passed the private-page
and overlapping user execution checks.

Elapsed milliseconds for a fixed amount of work split across one pinned
process per vCPU, one sample per cell, lower is better.

| Guest | 1 CPU | 2 CPUs | 4 CPUs |
| --- | ---: | ---: | ---: |
| arm64 HVF SwiftBSD | 130.3 | 67.8 | 38.6 |
| arm64 HVF FreeBSD | 155.6 | 79.9 | 40.2 |
| arm64 TCG SwiftBSD | 1363.1 | 786.0 | 539.3 |
| arm64 TCG FreeBSD | 1273.5 | 679.7 | 362.2 |
| amd64 TCG SwiftBSD | 3461.0 | 1672.5 | 861.4 |
| amd64 TCG FreeBSD | 3590.1 | 1697.8 | 895.3 |

The TCG sweep overlapped other host work, including a kernel build.
Repeating the four-CPU arm64 TCG pair without a concurrent build gave
353.1 ms on SwiftBSD and 343.0 ms on FreeBSD. Treat these short runs as
correctness and scaling checks. They measure user work with COW faults
and preemption. They do not measure parallel execution of the ordinary
syscall dispatcher or establish a performance win.

## Reproducing the 2A and 2B checks

The following commands use the repository's FreeBSD 15.2 userland and
verified reference media. Use `--fetch` on the first reference run if the
mini-memstick is absent.

```sh
for n in 1 2 4; do
    make -j2 check-smp SMP_CPUS="$n" || exit 1
    for arch in arm64 amd64; do
        python3 -B Tools/abi/smp_reference.py --arch "$arch" --cpus "$n" --accel tcg || exit 1
    done
done
make check-vm
make -j2 check-stack
make -j2 check-processes REFERENCE_FLAGS=--accel=tcg
make -j2 check-threads256 REFERENCE_FLAGS=--accel=tcg
make -j2 check-abi
for arch in arm64 amd64; do
    python3 -B Tools/abi/reference.py "$arch" --accel tcg --only \
        processfork procdesc scheduling spawn thrcreate sigwait fastblock fexecve || exit 1
done
```

At 7c12476, QEMU TCG passed the following checks on both arm64 and amd64.

| Check | SwiftBSD | FreeBSD 15.2 GENERIC |
| --- | --- | --- |
| SMP probe, pinned workers, migration, TLS and thread IDs | 1, 2, 4 CPUs | 1, 2, 4 CPUs |
| Initial thread exit, sibling join, replacement threads and exec | 1, 2, 4 CPUs | 1, 2, 4 CPUs |
| Process capacity and reuse | Passed | Passed |
| 256 simultaneous pthread workers | Passed | Passed |
| ABI suite | Passed | Eight probes listed above passed |
| VM checks including stale handles after exec and reuse | Passed | Kernel-internal |

The lifetime test in [smp.c](../Tests/smp.c) is outside the timed loop.
The elapsed time measures user computation with affinity changes. It cannot
establish concurrent syscall execution. The largest fixed frame in the four
desktop objects was 912,576 bytes. This passes the 1 MiB regression check
but exceeds both original bootstrap stack sizes. The 2E dispatcher uses
the larger wired stacks described above.
