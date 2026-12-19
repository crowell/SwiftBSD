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

2A, 2B and 2D are in place. The boot CPU still owns the ordinary dispatcher.
The next implementation step is 2C. Keep the join as the lifetime boundary.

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

Each change must keep the one-CPU path usable. Keep the existing join as
the lifetime boundary until VM invalidation and synchronization are in place.

### 2A. CPU-local execution context

Give each online CPU a stable context. Bind the current process, thread,
VM owner and frame on entry, including CPU 0 and borrowed address spaces.
Distinguish the hardware CPU from the thread's affinity and previous CPU.
Keep kernel stack ownership explicit. Check the available stack before moving
the full Swift dispatcher onto secondary stacks. Existing workers have 128 KiB
on arm64 and 512 KiB on amd64, compared with the 8 MiB boot stack.

Exercise repeated trap and timer returns with pinned threads. Check the
executing CPU, thread identity, stack isolation and teardown after migration.

[CPUContext.swift](../Kernel/CPUContext.swift) keeps a separate context
per hardware CPU. Each CPU checks its own stack pointer at initialization,
binding and release. These samples do not bound peak stack usage. CPU 0
temporarily releases the dispatcher binding during a worker round, because
it can run a different job. After a successful exec the dispatcher rebinds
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

[KernelLock.swift](../Kernel/KernelLock.swift) uses two FIFO ticket locks.
The order is **Giant then scheduler**. The scheduler lock may be taken
alone. Its callbacks only examine or update reservations. They must never
wait or take another lock. CPU-local tickets reject recursion, wrong-owner
unlock and inversion. arm64 waits with WFE and signals with SEV. amd64
waits with PAUSE. Giant is a transitional busy-wait lock until the scheduler
can park a kernel continuation.

After single-CPU initialization the dispatcher acquires Giant before
entering shared kernel code. Before returning to user mode it reserves
every executing thread under the scheduler lock, then drops both locks.
Ordinary kernel entries must release Giant and retry outside both locks if
a user round is outstanding. The joining dispatcher reacquires Giant and
clears the reservations only after every worker returns. The idle timer
also runs outside both locks. Scheduler storage, the active Task borrow
and the environment remain private to the boot CPU throughout this phase.
No AP can borrow them merely by taking Giant.

`make check-vm-smp SMP_CPUS=4` forces all three APs to take waiting
tickets before the boot CPU releases Giant. Every CPU increments a shared
counter 128 times, then the test checks the total and the participant mask.
The test continues through VM checks and two userland programs on each
architecture. Repeat with one CPU to check the uncontended case.

### 2C. CPU-local address spaces

Replace the global active supervisor alias in UserSpace.activate/read/write
with a context for the caller. Cover sparse mappings, fault handling, COW,
frame ownership and instruction cache synchronization. arm64 currently
restores TTBR0 before Swift resumes. amd64 retains the worker CR3 until
smp_user_finish. Define the same lifetime on both architectures. Track
active CPUs per VM. Quiesce affected CPUs or acknowledge TLB shootdowns before
reusing frames or moving mapped file views, even while other CPUs run user
code. Test identical VAs with different data, fork, remap, exit and slot reuse.

### 2E. One syscall path

Split Scheduler.runSlice into trap decoding, syscall entry, dispatch, blocking
and return. Use the same production dispatcher on the calling CPU. Preserve
indirect arguments, jail, Capsicum, audit, tracing, signals, errors and partial
I/O. Charge actual user, kernel, interrupt and idle intervals to each CPU.
Test ordinary openat, read, write and close on a nonzero CPU with CPU 0 busy.

### 2F. Independent scheduling

Replace per-round submit/join with a persistent loop on each CPU. Start with
a synchronized ready queue and enforce one execution owner per thread. Remove
the short-call exclusion. Preserve affinity, priorities, timers and preemption.
Then add CPU-local queues, locality and work stealing. Verify progress without
a global rendezvous, including when CPU 0 has no runnable work.

### 2G. Blocking and wakeups

Register the wait atomically with releasing the condition lock. Retain the
open description across sleep, release Giant before parking, and resume the
existing explicit continuation. Wake only eligible waiters. Test races with
signals, close/reuse, cancellation, short pipe writes and deadlines. Assert
that completed bytes are never replayed.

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
but exceeds both secondary stack sizes. Audit the actual dispatch call
chain and provide sufficient stack space before moving it to a secondary.
