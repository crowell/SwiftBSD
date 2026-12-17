# FreeBSD compatibility

SwiftBSD boots packaged FreeBSD 15.2 programs on its own Swift kernel. The
working target is userland binary compatibility on arm64 and amd64. A
production installation, arbitrary ports and existing FreeBSD kernel modules
are outside the capabilities of these images.

**Start with the [per-syscall inventory](Tools/abi/coverage.md).** It covers
all native and legacy entries in the release table. Each partial entry links
to its Swift dispatch site. A working program can still encounter missing
features, and a working syscall can leave many flag combinations untested.
No row implies full conformance.

## What a boot demonstrates

* FreeBSD's runtime linker and libc run the packaged binaries. The system
  profile starts `/sbin/init`, runs `/etc/rc` under [site settings](Config/rc.conf)
  and reaches getty, login and a real shell. Several services are disabled.
* The Xfce profile logs in as root via the guest serial console. A host
  launcher prepares a temporary home and starts Xorg, D-Bus and Xfce.
  The applications come from FreeBSD packages. The panel layout, start
  page, Xorg configuration and package selection are SwiftBSD-specific.
* Graphical tests check X11 windows, processes, pixels and actual pointer
  and keyboard events. They run commands through Xfce Terminal and follow
  a link in Dillo. A separate HTTP test serves a generated response from
  a controlled loopback endpoint. This leaves public web compatibility,
  HTTPS interoperability and application security unproven.
* Only the small `/data` filesystem survives shutdown. The boot volume
  contains a read-only copy of the release files. The guest cannot yet
  replace the system image through the normal FreeBSD upgrade process.
* [Package boots](README.md#install-freebsd-packages-in-a-persistent-guest)
  use an architecture-specific `/data` volume. FreeBSD pkg-static installs
  unmodified archives into a writable `/usr/local` linked to `/data/local`.
  The SQLite database, cache and installed programs survive a cold boot.
  The self-contained repository exercises local package management. The
  official online catalogue exceeds this disk's file-size limit.

## Reproduce failures and measure changes

Run from the repository root. Run suites one at a time to keep test disks,
logs and shared build artifacts separate.

```sh
make check-all
make audit-base
make check-vm-full check-vm-xfce
make check-reference REFERENCE_FLAGS=--fetch
make observe-abi
make check-packages check-packages-reference
make check-stack
make check-network check-storage check-system
make gaps-xfce ACCEL=hvf
make gaps-xfce-x86_64
python3 Tools/bench-boot.py --runs 3
```

`make audit-base` scans executables and scripts without running them. On
both FreeBSD 15.2 base images, six dynamic programs need the alternate
runtime linker address. The guest ABI suite traces library resolution
for `ypxfr`, `nfsdumpstate`, `rpc.yppasswdd`, `rpc.ypupdated`, `yp_mkdb`
and `yppush` without starting the services. Another 48 script
paths on each CPU request an interpreter other than `/bin/sh`. Some of those
interpreters are absent from the base distribution. Passing the parser check
alone says nothing about the system calls a program will use.

Omit `ACCEL=hvf` on hosts without Apple ARM virtualization. The gap targets
use a separate diagnostic build and run the full desktop test. They list
unsupported operations by program. Prioritize missing operations that
prevent a documented workload from completing. A feature probe with a
working fallback can be lower priority. Save each guest's `session.log`
before starting another desktop on that architecture.

`make check-abi` cross-links [small C programs](Tests/abi) against the
verified FreeBSD archive and stages them in temporary guest images. Add
an alphanumeric file such as `Tests/abi/example.c` with a normal `main`.
Check return values, errno, output memory and visible side effects. Print
`example probe passed` and exit zero only after every assertion succeeds.
For behavior that differs between environments, run the same input on a
stock FreeBSD reference system and explicitly identify SwiftBSD-only
expectations. An upstream ATF/Kyua run is still needed.

## What the syscall tests cover

`make check-reference` runs the ABI probes, the pthread workload and three
local IPC tests on each SwiftBSD architecture. It boots each stock
15.2-RELEASE GENERIC kernel from verified media in a disposable QEMU
snapshot, checks the SHA-256 of each test binary inside FreeBSD and requires
the same probe success markers and zero exit statuses. Omit
`REFERENCE_FLAGS=--fetch` after the first run. See the
[reference guide](Tools/abi/README.md#compare-real-kernels) for intentional
differences and instructions for rerunning one failing program.

There are three different measurements. The [inventory](Tools/abi/coverage.md)
counts source paths across build profiles. `make observe-abi` reports calls
actually entered by a diagnostic ABI guest, including setup and shutdown.
The reference probes assert specific results, errors and side effects. A
single probe can use many calls, and a successful return can still hide an
untested error path.

The `a441a25` survey used the 414 native slots in FreeBSD 15.2. The
ABI volume contained 62 tests. The pthread and IPC volumes added four
more for the stock comparisons. All 66 passed on SwiftBSD and FreeBSD
GENERIC on each architecture. Only the ABI volume contributes to the two
runtime columns below. The numbers include calls that completed with
an error in one invocation and returned a value in another.

| CPU | Partial routes across profiles | Explicitly rejected | No route | Entered in ABI guest | Returned a value at least once |
| --- | ---: | ---: | ---: | ---: | ---: |
| amd64 | 352 | 1 | 61 | 317 | 287 |
| arm64 | 349 | 1 | 64 | 318 | 285 |

Both diagnostic guests saw unsupported operations on `read`, `flock`,
`sched_setscheduler`, `rtprio_thread`, `mmap` and `procctl`. A single
unsupported option can set that flag even when other uses of the call work.
On both stock kernels, 12 missing routes also return `ENOSYS` for the
tested inputs. These include `shmsys`, the three `ffclock_*` calls,
`__setugid`, `nnpfs_syscall`, `afs3_syscall` and the five `rctl_*` calls.
The last five depend on resource accounting being disabled in the guest.
FreeBSD arm64 also returns `ENOSYS` for `break`, `semsys` and `msgsys`.
The inventory keeps these missing paths visible. Optional modules and
different boot settings can change results on stock kernels.

The package suite runs separately on both architectures. It checks aliased
file mappings, permissions and lifetime after close, fork and unlink.
It runs FreeBSD pkg-static against a private database, adds archives and
installs packages by name. It verifies checksums, runs tree, decompresses
a fixture with unzip, and checks that jq pulls in oniguruma. Lookup of
both shared libraries in the runtime linker cache checks that post-install
scripts ran. Arithmetic, regex and dependency removal tests check the actual
programs. SwiftBSD also verifies persistence across separate QEMU processes.
The GENERIC comparison runs inside a disposable guest chroot and also
creates a repository with `pkg repo`.

| Area | Exercised behavior and limits |
| --- | --- |
| Files and execution | Range copies, descriptor-relative paths, extended attributes, handle lookup and execution by descriptor. Volatile mounts support extended attributes, POSIX.1e ACLs, hard links, FIFOs and handle-based links. Handles require root. Hard links require owner or root. Descriptor execution is limited to ELF files. Chroot confines pathname and interpreter lookup. |
| Processes and signals | Thread-directed notifications, timed signal waits, process descriptors, fork, exit and resource accounting. The probes also cover legacy thread creation, atomic credential changes and timer profiling. The system runs one CPU. `RFSPAWN` suspends all parent threads until child exit or exec. Nested loans and general `RFMEM` remain unsupported. |
| IPC | System V messages, semaphore operations and undo, shared pages across fork, POSIX semaphores and message queues. System V supports eight segments of up to 8 MiB each and eight attachments per process. POSIX shared memory supports 16 objects of up to 8 MiB each. A mapped object cannot shrink. `SOCK_SEQPACKET` pairs support explicit record endings. Local stream sendfile supports regular files and POSIX shared memory. TCP sendfile remains unsupported. |
| Machine-specific operations | amd64 reads and sets the FS base. ARM64 `sysarch(ARM64_GUARD_PAGE)` enforces branch targets on BTI-capable CPUs across fork and protection changes. SwiftBSD leaves the BTI auxiliary-vector bit clear. SVE state is unsupported and `ARM64_GET_SVE_VL` returns `EINVAL`. |
| Tracing | A process can use `ktrace` to enable and clear its own `KTRFAC_USER` records. The `utrace` probe checks FreeBSD version 1 headers, thread IDs, exact payloads and error handling. Other facilities, inherited traces, tracing another process and clearing all users of a trace file remain unsupported. |
| Kernel discovery | FreeBSD `kldstat` enumerates the kernel image and actual built-in components. External FreeBSD kernel modules cannot load. |
| Audit | Six BSM calls preserve process audit IDs, sessions, terminal IDs and masks. There is no audit event trail. |
| Accounting | FreeBSD `lastcomm` reads per-process exit records. Integral RSS and block I/O counters remain zero. Records are skipped when the bounded log fills. |
| Heap | On amd64, `break` grows into unoccupied pages and checks resource limits. Shrink preserves unrelated mappings and protected image pages. FreeBSD 15.2 arm64 returns `ENOSYS` for this slot. The ARM64 probe expects that result and the dispatch inventory still lists the slot as absent. |
| Asynchronous I/O | Regular-file operations and memory locking run on later kernel entries. The current implementation accepts up to 16 requests per process and eight vectors per request with `SIGEV_NONE`. |
| Time | POSIX timers, timer descriptors, per-thread and process CPU time, and privileged changes to the guest wall clock. NTP reads and bounded frequency adjustments work. Automatic phase discipline and PPS remain unsupported. Clock adjustments disappear on reboot. |

## Remaining interfaces

The survey found 61 missing native routes common to the two architectures.
The counts below group them by subsystem. `unmount` is a separate explicit
rejection. ARM64 also lacks the three CPU-specific slots listed above.
See the [generated inventory](Tools/abi/coverage.md) for current per-call
status after the survey.

| Subsystem | Common missing slots |
| --- | ---: |
| Mandatory access control and security labels | 10 |
| Capsicum mode, rights, ioctl and fcntl limits | 9 |
| Jail configuration, descriptors and attachment | 7 |
| Mounts, quotas, swap, undelete and extended attribute control | 7 |
| Resource accounting and limits through rctl | 5 |
| NFS, RPC TLS and other filesystem service hooks | 5 |
| Dynamic kernel module operations and symbol lookup | 4 |
| Process tracing with `ptrace` and `pdptrace` | 2 |
| SCTP | 4 |
| Audit events and audit administration | 3 |
| Feed-forward clock operations | 3 |
| Legacy shared memory multiplexer and `__setugid` | 2 |

## Remaining work, in priority order

| Area | Next acceptance test |
| --- | --- |
| ABI correctness | Compare upstream libc, libthr, syscall and POSIX tests against the same stock release on both CPUs. Include error paths, ioctl and sysctl layouts, signal restart, descriptors, resource usage and VM protection flags. |
| Security and users | Run Xfce and services as an unprivileged user. Check credential transitions, permission enforcement, Capsicum rights and capability mode with negative tests. Add jails, auditing and isolation tests before exposing services. |
| VM and IPC | Run applications using shared mappings, POSIX and System V shared memory, robust process-shared mutexes and full kqueue filters. Stress teardown, descriptor reuse and memory pressure. |
| Persistent system | Boot a writable standard filesystem and recover after a forced shutdown. Verify cross-CPU mounts, fsync and rename ordering, ownership, links, timestamps, package install, upgrade and rollback. UFS and ZFS remain unimplemented. |
| Network | Exercise DHCP, IPv6, DNS, routing changes, real listeners, packet loss, TCP congestion and retransmission, and long-running service workloads. Current tests focus on static IPv4 and QEMU user networking. |
| Scheduling and performance | Remove fixed process, thread and descriptor ceilings. Add synchronization around shared tables before enabling additional CPUs. Measure login, desktop paint, input latency, idle CPU and sustained workloads separately. |
| Hardware and distribution | Validate ACPI, interrupts, time, PCI discovery, NVMe/AHCI, USB input, NICs, entropy and display on physical Intel systems. Then validate boot media, installation, updates and recovery on a published hardware matrix. QEMU UEFI is an emulation test. |

FreeBSD kernel drivers and modules rely on internal kernel APIs, locking,
memory management and object layouts. Reusing a FreeBSD executable does
not establish that a FreeBSD kernel module can be loaded. Drivers require
a port, a separate implementation or a deliberately supported compatibility
layer.

## Follow upstream

The [CI workflow](.github/workflows/freebsd-abi.yml) checks the guest release
and FreeBSD main on pushes, pull requests and weekly. It compares syscall
numbers, names, flags and declaration digests. It also verifies the
published inventory. See the [audit guide](Tools/abi/README.md) for local
commands, JSON output, pin updates and limitations.

For each release, keep the old guest pin while testing the new userland.
Review changed calls, generated headers, struct offsets, ioctls, sysctls,
ELF metadata and library behavior. Import or extend behavioral tests and
compare both architectures. Only update the guest pins, package catalogues
and compatibility claims after recording failures and resolving regressions.
The automated check detects declaration drift. It cannot implement new
features, detect every layout change or prove unchanged semantics.
