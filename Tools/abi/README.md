# FreeBSD syscall audit

Use Python 3.9+ and a local FreeBSD source tree. Run these commands from the
SwiftBSD root. No network, FreeBSD build, source-tree writes or guest boot are
needed. Git is only required for revision lookup and pinning.

```sh
src=/path/to/freebsd-src
python3 -B -m unittest discover -s Tools/abi -p 'test_*.py'
python3 -B Tools/abi/audit.py "$src" --check
python3 -B Tools/abi/audit.py "$src" --ref release/15.2.0 --expect release --check
python3 -B Tools/abi/audit.py "$src" --ref HEAD --json > /tmp/swiftbsd-abi.json
```

The default input is the working tree, including local edits. Use a commit ID
with `--ref` for reproducible input. Every run checks `sys/sys/syscall.h` against
`sys/kern/syscalls.master`, including numeric definitions, compatibility prefixes,
alias targets and SYS_MAXSYSCALL. It reports both differences from the guest
release and differences from the reviewed upstream revision. Run `--check`
after each upstream update. Exit 1 indicates drift from the chosen expectation
(default `current`) or a routed slot requiring ABI review. Exit 2 means an
input, parser or consistency error. Without `--check`, differences are informational.

## Reading the report

The JSON contains every slot, evidence locations by CPU and per-class totals.
For example, list native gaps for arm64 using jq if installed.

```sh
jq -r '.slots[] | select(.group == "native" and .status.arm64 == "absent") |
  [.number, .name] | @tsv' /tmp/swiftbsd-abi.json
```

* Native includes STD, NOSTD (optional modules) and both SYSMUX entries.
  Legacy includes all COMPAT generations, even those hidden from syscall.h.
  Reserved, obsolete, unimplemented and NODEF slots are excluded from both totals.
* Partial means a matching Swift dispatch site exists. The scanner combines
  optional profiles and checks architecture guards, including amd64 `break`.
  A given image may contain fewer routes. The reported guard expressions
  describe the source sites and may omit requirements at their callers.
* Rejected records reviewed denial-only paths in `DENIALS`. Absent means
  no route was found by the scanner. Review means a route cannot safely be
  associated with the release ABI. A changed slot never inherits coverage.
* The scanner follows selected `switch r.x8` statements and the syscall
  multiplexers in `DISPATCH`. Update these lists and tests when dispatch
  moves or the Swift switch style changes. Review new branches for unconditional
  errors. No route certifies correct behavior. Test argument passing, errors,
  pointer validation, struct layouts, flags and concurrency in both guests.

### MAC labels in the default guest

The [MAC probe](../../Tests/abi/mac.c) targets the FreeBSD 15.2 GENERIC
configuration with `security.mac.labeled` equal to zero. The framework
is discoverable through `mac_is_present(NULL)`, but no policy provides a
label, a custom syscall or an access decision. Process and PID queries
can omit absent optional elements. A required unknown element fails with
`EINVAL`. An ordinary `mac_execve` with no label can replace the image.

File and link requests in the default guest fail before reading the
path. Descriptor requests copy in the label and check the descriptor before
reporting unsupported labeling. Process relabeling and labeled `setcred`
also validate the label first, preserving credentials on failure.
`mac_syscall` checks the policy name and returns `ENOSYS` for an absent
policy. It remains in `DENIALS` because none of the Swift policies own a
private syscall hook. SwiftBSD cannot load external MAC policies.

### Optional MAC/Biba labels

Run `make check-biba REFERENCE_FLAGS=--fetch` on first use and omit the
fetch flag with cached media. It builds SwiftBSD with `-DMAC_BIBA` for
both CPUs. The reference runner preloads the release's `mac_biba.ko`
before booting FreeBSD GENERIC and enables multilabel on its disposable
UFS2 volume. The same [probe](../../Tests/biba.c) runs on all four
guests. The SwiftBSD test also runs FreeBSD `setpmac`, `getpmac`,
`setfmac` and `getfmac` across separate processes.

The opt-in profile implements credential labels with integrity ranges,
numeric grades, 256 compartments and the distinguished high, low and
equal levels. It handles label selection, fork and exec inheritance,
`setcred`, process label visibility and signal checks. Volatile scratch
inodes hold effective labels shared by file descriptors and hard links.
Link operations can act on a symlink separately from its target.
The policy checks directory traversal, open and metadata access.
A high-integrity process cannot open a lower-integrity file for reading.
A lower-integrity process cannot open a higher-integrity file for writing.

The SwiftBSD labeled object mask reports only credentials and vnodes.
Read-only base labels are fixed and scratch labels disappear on reboot.
The profile leaves existing opens valid across relabeling. It omits
policy toggles, global privilege checks, label persistence, IPC, socket
and network labels, and comprehensive enforcement of every kernel access
path. Treat this as a compatibility experiment with no isolation guarantee.

### Optional interface policy

In a disposable network guest, root can enable the Swift implementation
of FreeBSD `mac_ifoff`. It starts with loopback allowed and other interfaces
blocked. The following sequence tests that default, allows external traffic
and unloads the policy.

```sh
kldload mac_ifoff
kldstat -m mac_ifoff
ping -4 -n -t 1 -c 1 10.0.2.2
sysctl security.mac.ifoff.other_enabled=1
ping -4 -n -c 1 10.0.2.2
kldunload mac_ifoff
```

Only `mac_ifoff` and `mac_ifoff.ko` are supported load names. SwiftBSD
activates code already linked into the kernel and reports the separate
policy state's size. There is no loader for external kernel object files.
The policy does not allocate labels. The `bpfrecv_enabled` setting has no
effect until a BPF receive path exists.

[The ABI probe](../../Tests/abi/ifoff.c) checks module discovery, privilege,
settings, rejection of duplicate loads and reset on reload. It also verifies
UDP loopback when networking is present. The stock comparison configures
`lo0` inside the single-user snapshot. The default SwiftBSD ABI image omits
the NIC. Run `make check-network` for the networked guests on both CPUs.
That suite uses the release's utilities to block and allow a ping and
checks loopback TCP with the policy loaded. Host tests cover queued frames,
receive filtering and writes on an existing loopback connection.

### Resource accounting

`make check-rctl REFERENCE_FLAGS=--fetch` builds SwiftBSD with `-DRACCT`
and boots both stock GENERIC guests with `kern.racct.enable=1`. Omit the
fetch flag for cached media. The [probe](../../Tests/rctl.c) exercises
the five process rule and usage calls, checks pthread admission and denial,
fork inheritance, replacement and removal. The SwiftBSD test also invokes
FreeBSD's `rctl` utility. The ordinary guest leaves accounting disabled,
as checked in [optional.c](../../Tests/abi/optional.c).

Only privileged process subjects with `nthr:deny` limits are implemented.
Usage includes CPU, virtual memory, wall time, process and thread counters.
User, login class and jail rules, other actions and wildcard removal are
unsupported. No combination of Capsicum, jail, MAC and RCTL features in
these experimental guests provides a validated isolation boundary.

## Refreshing the baseline

Use reviewed commit IDs from `baseline.json` to regenerate the existing
snapshot or substitute a new revision after inspecting the reported changes.
Keep the guest pin until the actual userland changes.

```sh
python3 -B Tools/abi/audit.py "$src" --release-ref 188a89823921121b43c933fdee8060a1775d8dab \
    --ref b88a355f2f3deff6bcc9275ced4d7268ea4718eb --pin /tmp/abi-candidate.json
diff -u Tools/abi/baseline.json /tmp/abi-candidate.json
```

The output must be a new file. Review differences before replacing the checked-in
baseline and re-running both checks. Pinning stores slot-indexed arrays of
`[flags, name, declaration]` for the release and only differing rows and length
for CURRENT. A declaration is the first 128 bits of SHA-256 over whitespace-normalized
tokens of the annotated pseudo-prototype. Placeholder rows have no digest.
Renumbering changes the affected slots. Argument names, SAL annotations and
generator flags can trigger review even when binary layouts are unchanged.
Audit event tags, typedef expansions, structure definitions, calling conventions,
ioctl numbers, sysctl nodes and freebsd32 are outside this check.

The [ABI workflow](../../.github/workflows/freebsd-abi.yml) runs on pull requests,
pushes to main, manual dispatch and Mondays at 08:17 UTC. Separate jobs compare
the pinned release commit and FreeBSD main. Each checks out only the two input
files from FreeBSD and never executes upstream scripts. Inspect the changed
slots in the job log, implement or document any gaps, then review a regenerated
baseline. The job does not update a pin automatically.

## Observe unsupported calls during a real desktop boot

Use a separate diagnostic kernel with a disposable disk and restricted QEMU
network. Run one profile at a time in a checkout. Ordinary kernels omit the
diagnostic code.

```sh
make gaps-xfce ACCEL=hvf
make gaps-xfce-x86_64
python3 -B Tools/abi/gaps.py .build/xfce/aarch64/session.log --json
```

Omit `ACCEL=hvf` for ARM64 software emulation. After a successful boot, the
target groups serial markers by release slot and executable name. You can
also parse the log from a failed boot. Each process reports the first
ENOSYS and EOPNOTSUPP for each syscall number below 640 during normal
syscall return. Fork inherits the seen bits and exec resets them. No user
pointers or arguments appear in markers. Command names are truncated and
sanitized. A regular smoke test overwrites the same per-CPU session log.

This is a workload sample. An application can fall back after a failed
feature probe, or fail for unrelated reasons. The report omits unsupported
flags that return other errors, differences on successful calls and
nonstandard return paths. Serial output can also contain guest text and
is not a trusted audit log.

## Compare real kernels

Run the same dynamically linked probe binaries on SwiftBSD and stock
FreeBSD 15.2-RELEASE GENERIC. The first run needs the matching base archives
and permission to fetch the official mini-memstick images. The target
runs the ABI, pthread and local IPC guest suites on both SwiftBSD kernels,
then compares the compiled programs on both release kernels.

```sh
make check-reference REFERENCE_FLAGS=--fetch
make check-reference
```

Use `make check-nlm` to compare a live network lock manager separately.
Both architectures start the kernel service on a single IPv4 UDP loopback
address and exchange NLMv4 NULL, TEST, LOCK, CANCEL and UNLOCK calls. The
probe checks grace and reclaim handling, stale file handles, signal-driven
shutdown and rebinding. GENERIC runs the stock rpcbind and rpc.statd on
loopback. The SwiftBSD probe answers and checks the RPCBIND and status
monitor messages itself. SwiftBSD has no NFS exports, remote lock grants,
TCP or IPv6 NLM service, or general rpc.lockd support.

The reference boots require standalone QEMU with its bundled EDK II
firmware. Set `QEMU_FIRMWARE` to the directory containing the edk2 images
if QEMU is installed elsewhere. ARM64 uses HVF on Apple silicon. Use
`REFERENCE_FLAGS=--accel=tcg` for software emulation on both architectures.
After `make check-abi`, rerun a subset on one stock kernel with

```sh
python3 -B Tools/abi/reference.py amd64 --only notify ksem
python3 -B Tools/abi/reference.py arm64 --image .build/ipc.img --only socketat socketpaths
```

For an SMP comparison, run the same [thread affinity and arithmetic
probe](../../Tests/smp.c) on both kernels. Build the SwiftBSD test images
first. The stock runner reuses their ELF binaries and checks that FreeBSD
actually brought up the requested CPU count. Both guests get 2 GiB of RAM.
The elapsed time in microseconds covers the threaded workload. A separate
file and pipe test exercises the ordinary dispatcher on pinned CPUs.
SwiftBSD verifies per-CPU syscall counts. On two or more CPUs the
single-user SwiftBSD test also requires a secondary file handler to begin
and finish within a single CPU 0 user interval. The GENERIC run checks the same
results without the SwiftBSD diagnostic. The file loop reports nanoseconds
per open, write, seek, read, close and byte comparison together. The pipe
test times 128 one-byte round trips after a warmup exchange. The parent
runs on CPU 0 and the child on the last CPU. The reported time includes
both syscalls and scheduling in each direction. The stock runner also
requires the [pthread probe](../../Tests/threads.c) to pass, including
close and reuse, cancellation, interrupted writes and rearmed timers.
Rebuild the SMP images after changing either C file. Keep the acceleration
mode and CPU count the same when comparing kernels.

The mutable test overwrites and rereads an independent file per CPU.
On multiple CPUs under HVF, the test requires overlapping data transfers
on different CPUs and inodes, excluding lock waits. A separate test checks
every record written through aliases with a shared file offset. The rings
test sends and verifies 3,073-byte messages on independent pipes. Compare
the [step 3 results](../../Docs/SMP.md#step-3-measurements) using the same
guest binaries on FreeBSD tmpfs or the default UFS memory disk.

```sh
make check-smp-hvf SMP_CPUS=4
python3 -B Tools/abi/smp_reference.py --arch arm64 --cpus 4 --accel hvf --tmpfs --fetch
make check-smp SMP_CPUS=4
python3 -B Tools/abi/smp_reference.py --arch arm64 --cpus 4 --accel tcg --fetch
python3 -B Tools/abi/smp_reference.py --arch amd64 --cpus 4 --fetch
```

Use 1 through 4 CPUs. Omit `--fetch` with cached release media. Logs go
to `.build/reference/smp-<arch>-<cpus>.log` with a `-tmpfs` suffix before
`.log` for tmpfs runs.

The [parallel build check](smp_build.py) boots the SwiftBSD desktop kernel
with FreeBSD base userland and a fresh disposable package disk. It runs
FreeBSD make and Clang, links and executes a program, then changes one
source and checks the exit status after rebuilding.

```sh
make .build/smp.img .build/xfce-packages-hvf.elf
python3 -B Tools/abi/smp_build.py --accel hvf --cpus 4
```

The optional [process SMP check](smp_processes.py) uses the same single-user
kernels and pinned archives. It builds [one probe](../../Tests/smp-processes.c)
per architecture and boots isolated FreeBSD 15.2 and SwiftBSD guests with
one, two and four CPUs under multithreaded TCG.

```sh
python3 -B Tools/abi/smp_processes.py --arch amd64 --fetch
python3 -B Tools/abi/smp_processes.py --arch arm64 --fetch
```

Each run divides 256 million updates among one, two or four forked workers,
then repeats with one worker pinned to each CPU. Workers use the same
virtual addresses and verify their private copies across preemptions.
The runner compares `wait4` user time, elapsed time, `kern.cp_times` and
`kern.cp_time`. It also samples `sched_getcpu` during each compute interval
to count actual migrations; pinned workers must never move. Both CPU
measurements must exceed elapsed time by 10%
with multiple workers. SwiftBSD must also report overlapping process
execution. The measured speedup is informational because host load affects
TCG. A 120-second timeout bounds each workload. Use `--cpus 4` or
`--only swiftbsd` for a shorter run. Logs go to
`.build/reference/smp-processes-<arch>-<cpus>-{freebsd,swiftbsd}.log`.

The [syscall SMP probe](smp_syscalls.py) checks direct and indirect
getpid/getppid, credential IDs and clock_getres on independent pinned
processes. Its clock test alternates a private page and a 16-byte result
crossing two pages, then writes an ordinary main-stack result. The SwiftBSD
runner verifies per-core fast-call counters, including the AP cross-page path
and repeated main-stack copyouts on every core with four pinned workers.
COW pages, an inherited stack page, unmapped second pages and file-backed
MAP_SHARED mappings exercise the fallback. The stack test also verifies that
MAP_FIXED cannot overlay the reserved main stack. Use the package kernel to
require the shared-file case; the small base kernel does not implement file
mmap. Before the timed runs, the probe checks a sole CPU0 clock burst, then
fork, COW and EFAULT transitions. With four guest CPUs, a single pinned
worker must also report repeated CPU0 fast calls; other syscalls still use
the direct path. Each child records the interval covering its tight syscall
loop; the runner reports the span and the interval when every worker was
active together, separate from setup and wait overhead. On ARM64, the same
probe also compares direct and indirect monotonic `clock_gettime` across
pinned CPUs, checking ordered results, EINVAL, EFAULT, private COW pages,
cross-page writes, and file-backed shared mappings against stock FreeBSD.
FreeBSD libc may answer the direct call through vDSO, so the indirect raw
syscall is the kernel-path timing comparison. Invalid-pointer errno probes
also use the raw syscall because a vDSO store can fault in user mode. On a
multi-CPU ARM64 guest, repeated successful private monotonic queries may
enter the same bounded CPU0 batch as clock resolution; the probe checks this
through fork, COW, EFAULT and signal delivery and requires fast calls from
single-process direct and indirect loops.

```sh
python3 -B Tools/abi/smp_syscalls.py --arch arm64 --cpus 1 4 --require-fast --fetch
python3 -B Tools/abi/smp_syscalls.py --arch amd64 --cpus 1 4 --require-fast --fetch
make .build/xfce-packages.elf
make -f Arch/x86_64/Makefile .build/x86_64/XfcePackages.img
python3 -B Tools/abi/smp_syscalls.py --arch arm64 --cpus 1 4 --only swiftbsd --packages-kernel --require-fast
python3 -B Tools/abi/smp_syscalls.py --arch amd64 --cpus 1 4 --only swiftbsd --packages-kernel --require-fast
```

The package run needs the matching Xfce package kernel and 4 GiB of guest
RAM. On ARM64 with `--accel hvf`, the runner selects the GICv3
`.build/xfce-packages-hvf.elf`; an explicit `--kernel` must match the chosen
timer profile. The guest image and reference media are disposable. Both kernels return
EFAULT for a result crossing an unmapped page; stock FreeBSD can already have
modified the first page, while SwiftBSD validates the whole result first.

The [realtime SMP probe](smp_wallclock.py) compares raw `gettimeofday` and
`clock_gettime` with stock FreeBSD on one and four CPUs. It also checks the
optional timezone output, invalid pointers, `CLOCK_SECOND`, unpinned workers,
per-core fast-call counts, overlapping execution and agreement with the
guest's wall clock. Each CPU takes a private snapshot of the guest's time
mapping in exclusive dispatch. A new directory writer invalidates the snapshot
so a clock adjustment forces ordinary dispatch.
`--require-fast` verifies that repeated raw calls execute on secondary CPUs
and that the one-CPU realtime fallback stays within four times the same
guest's `gettimeofday` duration. Omit it with a pre-feature kernel for an A/B
timing control.

```sh
make .build/xfce-packages-hvf.elf ACCEL=hvf
make -f Arch/x86_64/Makefile .build/x86_64/XfcePackages.img
python3 -B Tools/abi/smp_wallclock.py --arch arm64 --accel hvf --cpus 1 4 --require-fast
python3 -B Tools/abi/smp_wallclock.py --arch amd64 --cpus 1 4 --require-fast
```

The [positioned-read SMP probe](smp_pread.py) compares direct and indirect
`pread` against stock FreeBSD on one and four pinned processes. It checks
offset preservation, EOF and invalid-pointer ordering, Capsicum, descriptor
reuse and COW fallback. The SwiftBSD AP path is limited to a regular file
in the immutable boot image and a resident private destination of at most
256 bytes. A separate [installed UFS probe](../../Tests/native_pread.py)
checks an entire native regular file of at most 256 bytes copied into the
worker job during exclusive dispatch. Its output must be a resident
private page. Mutable mappings, capped descriptors, ZFS and larger
native files use ordinary dispatch on the calling CPU. Native writes and
package file growth still use exclusive dispatch.
Build a private native-login EFI app, install a fresh UFS disk with
`Tools/distribution/bsdinstall.py`, then run the installed-root probe with
`--core-only --arch arm64 --fs ufs --accel hvf --cpus 4 --app APP DISK`
(or `--arch amd64 --accel tcg`). The probe copies the source disk, compares
the same binary on stock FreeBSD, requires per-CPU worker calls on SwiftBSD,
and cold-checks the copy with FreeBSD. Add `--pkg-archive PKG.PKG` to stage a
cached official FreeBSD `pkg` archive and measure an offline `pkg-static add`
on that installed root. The full probe without `--core-only` retains the
open-target rename test, which currently exposes a native filesystem parity
gap.
Four-worker runs require repeated fast calls on secondary CPUs and report
worker overlap and per-core counters. Both source images and stock media are
disposable; omit `--fetch` after the release media is cached.

```sh
make .build/xfce-packages-hvf.elf
make -f Arch/x86_64/Makefile .build/x86_64/XfcePackages.img
python3 -B Tools/abi/smp_pread.py --arch arm64 --accel hvf --cpus 1 4 --packages-kernel --fetch
python3 -B Tools/abi/smp_pread.py --arch amd64 --cpus 1 4 --packages-kernel --fetch
```

The [fstat SMP probe](smp_fstat.py) compares the exact 224-byte FreeBSD
`struct stat` record for regular files, then measures direct and indirect
`fstat` on one, two and four pinned processes. It also checks Capsicum
rights reduction, invalid and COW destinations, descriptor reuse and exec.
It compares complete stat bytes after chmod and truncate on `/root` when
writable, falling back to `/tmp` on read-only installer media.
SwiftBSD checks a private snapshot against the directory writer generation and may
copy it only into resident private pages. Special nodes use ordinary dispatch. The
runner checks worker overlap and per-core fast-call counts. Use disposable
base images and stock FreeBSD guests, with equal CPU count and acceleration
for each comparison.

```sh
python3 -B Tools/abi/smp_fstat.py --arch arm64 --accel hvf --cpus 1 4 --packages-kernel --fetch
python3 -B Tools/abi/smp_fstat.py --arch amd64 --cpus 1 4 --packages-kernel --fetch
```

The optional [truss(1) comparison](truss.py) runs the same unmodified
FreeBSD 15.2 executable on both kernels. Use the single-user kernels
and base images from `make check-smp`. Omit `--fetch` with cached media.

```sh
python3 -B Tools/abi/truss.py --arch amd64 --fetch
python3 -B Tools/abi/truss.py --arch arm64 --fetch
```

The checks cover decoded `writev` data and results, a shell pipeline
with two followed children and their wait statuses, a handled signal,
and syscall summary counts. Each command has a 60-second timeout.
Only programs launched by the tracer are inspected. SwiftBSD supports
single-threaded tracees that opt in with `PT_TRACE_ME` and their
followed children. Use `--cpus 4` for SMP or `--only swiftbsd` for a smoke
test. Logs go to `.build/reference/truss-<arch>-{freebsd,swiftbsd}.log`.

To compare stock [top(1)](top.py) on the same CPU count, build the
single-user kernels and pinned base archives with `make check-smp`.
Run these commands from the repository root. Omit `--fetch` once the
FreeBSD mini-memstick images are cached.

```sh
python3 -B Tools/abi/top.py --arch arm64 --fetch
python3 -B Tools/abi/top.py --arch amd64 --fetch
```

Each command runs two isolated QEMU guests using TCG and four CPUs by
default. Use `--cpus` for two to four CPUs. The runner verifies that the
release's `/usr/bin/top` in the SwiftBSD test image and on the GENERIC
installer have identical SHA-256 digests. It cross-links a [two-thread
workload](../../Tests/hot.c) once and runs that same ELF in both guests.
No network device or installed system disk is attached.

The test records the clock and CPU sysctls, checks the size of the serial
terminal across exec, then runs three one-second batch samples per view.
It checks the process view and `-H -T -P` thread view at idle and with one
busy thread pinned to CPU 1. After the first sample, one busy CPU should
account for roughly 25% user time on a four-CPU guest. The remaining CPUs
should stay mostly idle. Interactive runs wait for timer updates and send
`P`, `H` and `q` through the serial console to verify both redraws and a clean
exit. Logs including the terminal escape sequences go to
`.build/reference/top-<arch>-{freebsd,swiftbsd}.log`. Use `--log-dir` for a
separate run or `--only swiftbsd` for a single-kernel smoke test.

To compare the [sysctl(8) inventories](sysctls.py), build the single-user
kernels and base images and run the following commands. Omit `--fetch`
with cached release media.

```sh
make .build/base.elf .build/base.img
make -f Arch/x86_64/Makefile .build/x86_64/Full.img .build/x86_64/base.img
python3 -B Tools/abi/sysctls.py --arch amd64 --fetch
python3 -B Tools/abi/sysctls.py --arch arm64 --fetch
```

Each pair of isolated guests runs the same release `/sbin/sysctl`, verified
by SHA-256. The default uses one CPU and TCG. Set `--cpus` for up to four
CPUs. The runner checks global and subtree walks, direct lookups, types,
formats, descriptions, usage errors and an unknown name. Both page-size
queries must report 4096, including `vm.stats.vm.v_page_size` used by htop.

The serial logs and `-aN` name lists go to `.build/reference/` or
`--log-dir`. The `sysctls-<arch>.tsv` comparison lists each enumerated
name and its `-at` type in each guest. A blank means the type was absent
from that walk. The script also probes optional names directly. Inventory
differences are informational. Counts include interior nodes, devices and
allocator statistics that vary with the kernel and hardware. Plain `-a`
skips some entries and includes multiline values. To repeat a comparison
after a kernel change, pass `--reference-log` with the matching
`sysctls-<arch>-freebsd.log`. Use `--only swiftbsd` for a smoke test.

The optional [VM pressure check](vm_pressure.py) uses the same kernels
and pinned base archives. Each run builds [one probe](../../Tests/vm-pressure.c)
for the target architecture and runs it in two disposable single-user guests.
The FreeBSD guest verifies the probe's SHA-256 before execution.

```sh
python3 -B Tools/abi/vm_pressure.py --arch amd64 --fetch
python3 -B Tools/abi/vm_pressure.py --arch arm64 --fetch
```

The probe checks the `vm.vmtotal` ABI, charges for 32 MiB mappings,
system calls, context switches, faults, fork counters and legacy four-byte
counter reads. It tries up to five concurrent children for each mapping
state, first untouched, then written and finally released with `MADV_FREE`.
Strict reservations can cause `fork` to return `ENOMEM`. At least one child
must start, the counter must match the number started, and another fork
must succeed after unmapping while the earlier children are alive.
The logs in `.build/reference/vm-pressure-<arch>-{freebsd,swiftbsd}.log`
include page totals, reservations in bytes, event deltas and the interrupt
count during a CPU-bound loop.

The [socket path probe](../../Tests/socketpaths.c) runs in the IPC suite with
AF_LOCAL enabled. It compares listener and accepted socket flags, short
address buffers, directory-relative names, peer close and SIGPIPE behavior
after a half-close. Run `make check-ipc` for both SwiftBSD guests.

A full run rejects a volume with missing or unexpected test names. Use
`--only` for an explicit subset. Rebuild the volume after editing a probe
because its name alone cannot detect a changed source file.

The runner checks the SHA-256 of the release disk, boots it through EFI
with writes redirected to a temporary snapshot and disables guest networking.
It copies the ELF files directly from the SwiftBSD test volume to a read-only
tar disk. Inside FreeBSD, a single-user shell formats a fresh memory disk as
UFS2, extracts the probes there and checks each binary's SHA-256. The
semaphore and message queue tests load the release's optional `sem` and
`mqueuefs` kernel modules. Each probe
must exit zero and print its success line. The per-CPU serial logs under
`.build/reference` include the kernel version, binary digests and statuses.

The runner exports `STOCK_FREEBSD_TEST=1` in the reference shell for explicit
differences. FreeBSD can defer MADV_FREE reclamation, permit writable code
on request, vary normal priorities and quantum under ULE, and allow root to
select FIFO and round-robin scheduling. SwiftBSD checks its own stricter W^X
policy, immediate reclamation and fixed scheduling behavior. FreeBSD UFS2
can decline an atomic name exchange that the SwiftBSD temporary filesystem
must complete. The ARM64 `sysarch` probe accepts a valid SVE vector length
on stock kernels where the CPU supports it. SwiftBSD has no SVE context
switching and must report `EINVAL`. The optional-call probe assumes GENERIC
defaults, including resource accounting disabled and no third-party filesystem
modules. The wall-time probe steps and slews the clock **inside the
disposable guest**, then restores its prior value plus elapsed time. Never set
the stock test flag on a production system. A passing probe
covers the exercised inputs only. This suite does not replace upstream Kyua.

### Compare editor saves with stock FreeBSD

After `make check-packages-reference` has populated both package caches
and the release media are available, run either opt-in network test.

```sh
python3 -B Tools/abi/pkg_reference.py arm64 --online-editors
python3 -B Tools/abi/pkg_reference.py amd64 --online-editors
```

Each command boots a disposable 3 GiB GENERIC guest with QEMU user
networking and no host directory sharing. The guest runs the verified
`pkg-static` bootstrap inside a UFS2 memory-disk chroot, updates the signed
FreeBSD quarterly catalogue, installs Neovim and Vim, and runs `pkg check -s -a`.
It checks file contents after headless scripts and the Xfce test's interactive
save commands on a guest pseudo-terminal provided by `script(1)`.
The desktop session itself is tested separately. Logs under
`.build/reference/editors-<cpu>.log` record the actual package versions.
The ordinary reference suites keep networking disabled.

### Measure a Firefox install on stock FreeBSD

Use the same cache and release media as the editor test. Each run needs an
8 GiB GENERIC guest, a fresh 6 GiB swap-backed UFS2 volume inside the guest
and network access for the signed quarterly catalogue and all dependencies.

```sh
python3 -B Tools/abi/pkg_reference.py arm64 --online-firefox
python3 -B Tools/abi/pkg_reference.py amd64 --online-firefox
```

Each run starts with an empty package database, installs Firefox in the
chroot and records filesystem usage, entry counts and package count.
It checks dependencies and checksums with `pkg check -d -a` and
`pkg check -s -a`, then runs `firefox --version`. The test leaves the
browser UI closed. See `.build/reference/firefox-<cpu>.log` for script
output, triggers, warnings and the package versions.

## Measure the calls the ABI workload reaches

Run `make observe-abi` to boot diagnostic kernels with the same ABI
images used by `make check-abi`. The separate pthread and local IPC suites
are excluded from this survey. Every guest program must still pass.
The ARM64 report is `.build/observe.json` and the amd64 report is
`.build/x86_64/observe.json`. Each has one row per native release slot.

Run `make observe-all` to boot the ABI, local IPC and SCTP workloads on
each CPU. The IPC image also runs the stock logging service. The SCTP
workload uses isolated QEMU networking. Every guest workload must pass.
Each shutdown report is independently validated before taking the union.
The combined per-CPU reports are `.build/observe-all.json` and
`.build/x86_64/observe-all.json`. This target fails if any native slot
was never entered. Use `make check-native` to run the complete survey together with
the pthread workload and run the same ELF binaries on FreeBSD 15.2 GENERIC.
The reference guest loads the SCTP module after the route-free RPC test.
Add `REFERENCE_FLAGS=--fetch` on the first run to obtain verified media.

* `dispatch` is the static inventory across all kernel profiles.
* `entered` counts a decoded request from the guest, including the shell,
  runtime linker, setup and shutdown. Retrying a blocked call adds no hits.
  An indirect trap records both the actual `syscall` or `__syscall` slot
  and the target operation. Only the target can record a return.
* `value` and `errno` record whether at least one request took the ordinary
  return path with a value or error. Both can be true. Calls such as successful
  exec, signal return and exit can bypass that path.
* `unsupported` marks any ordinary return of ENOSYS or EOPNOTSUPP. A probe
  can intentionally test a rejected option on a supported call.

These are observations about a workload. They cannot establish conformance
or attribute a call to an individual test. The masks contain only syscall
numbers and are printed on shutdown. Normal builds omit the instrumentation.
