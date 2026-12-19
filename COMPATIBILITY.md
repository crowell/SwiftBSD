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
* The standalone UEFI desktop also starts FreeBSD newsyslog and
  syslogd with network sockets disabled. Its log files last for one
  boot. The default desktop keeps cron disabled. The `--cron`
  installer variant enables stock cron with an empty, private tmpfs
  spool. Its test installs a regular minute job through `crontab -e`,
  checks its output and syslog entry and removes it. User crontabs
  do not survive a reboot. No release maintenance jobs are scheduled.
* Current native login installations can use the FreeBSD `xorg` and
  `xfce` packages on the same writable UFS disk. [Run startx after
  login](Tools/desktop/README.md#start-xfce-from-an-installed-console).
  This uses a privileged Xfce session with software rendering. Direct
  virtual USB input is polled on QEMU ICH9 EHCI and emulated xHCI.
  Physical USB hardware, hubs and hotplug remain unverified.
* The direct Xfce profile logs in as root via the guest serial console.
  A host launcher starts Xorg, D-Bus and Xfce. The standalone UEFI
  installer starts them from FreeBSD's rc.local as root before serial
  login. Both installers support an offline two-boot test. The package desktop uses
  `/data/home`. Other profiles start with a temporary home.
  The applications come from FreeBSD packages. The panel layout, start
  page, Xorg configuration and package selection are SwiftBSD-specific.
* Graphical tests check X11 windows, processes, pixels and actual pointer
  and keyboard events. They run commands through Xfce Terminal and follow
  a link in Dillo. A separate HTTP test serves a generated response from
  a controlled loopback endpoint. This leaves public web compatibility,
  HTTPS interoperability and application security unproven.
* [Native installed guests](Arch/uefi/BSDINSTALL.md) persist files on
  UFS2 or single-disk ZFS. New desktop disks keep home, the package
  database and cache, and installed files under `/usr/local` on the root.
  The kernel still pins boot files and selected configuration. Native
  desktop entries can grow beyond the initial 131,040 using private RAM.
  ZFS intent capacity depends on pool geometry, space and the replay
  index. [Renew the log offline](Arch/uefi/BSDINSTALL.md#renew-a-swiftbsd-zfs-log)
  before it fills. Use a disposable disk for testing.
* [Installed consoles](Arch/uefi/BSDINSTALL.md#install-packages-on-a-networked-console)
  bootstrap the signed FreeBSD pkg on a writable UFS2 or ZFS root. They
  use the root filesystem for installed binaries and package databases.
  New console configurations skip the optional `pkg rwhich` index because
  the extracted index can exceed the temporary filesystem's budget.
  Fetching a catalogue for kernel modules does not enable loading them.
* Ordinary image boots keep the base read-only and persist only `/data`.
  [Serial package boots](README.md#install-freebsd-packages-in-a-serial-guest)
  link `/usr/local` to `/data/local`. [Desktop package boots](README.md#install-from-xfce-terminal)
  merge new files into the existing `/usr/local` tree. The installation
  database, cache, service accounts and added files survive shutdown.
  Atomic replacements can cover bundled files. Unlinking a replacement
  reveals the original read-only file.
* Interactive package desktops run FreeBSD pkg-static directly against
  signed quarterly mirrors over HTTPS. QEMU provides IPv4 networking.
  The guest can update and search the full ports catalogue. The separate
  kernel-module repository and optional reverse file index are disabled.
  Installation remains limited by storage, address space and the services
  and kernel features each package requires. The separate v7 snapshot desktops have
  131,040 entries and about 7.9 GiB of storage by default. The 4–64 GiB
  disk range includes space for two complete snapshots. On the expanded
  format, ordinary reads and writes can exceed the resident payload cache.
  Firefox and its dependencies installed from quarterly on both CPUs.
  The Xfce test checks libdeflate hard links, service accounts and package
  integrity after a cold boot. On both architectures, the stock browser
  displayed a local page and opened and closed a second tab in the same
  window. The separate `--firefox-gui` check verifies titles and rendered
  pixels with a fresh profile. ARM64 also displayed www.freebsd.org over
  HTTPS. Larger workloads can still run out of frames or thread contexts.

## Reproduce failures and measure changes

Run from the repository root. Run suites one at a time to keep test disks,
logs and shared build artifacts separate.

```sh
make check-all
make audit-base
make check-vm-full check-vm-xfce check-vm-packages
make check-threads80 REFERENCE_FLAGS=--fetch
make check-threads256 REFERENCE_FLAGS=--fetch
make check-reference REFERENCE_FLAGS=--fetch
make observe-all
make check-packages check-packages-reference
make check-rctl
make check-biba check-nlm
make check-sctp
make check-ffclock
python3 -B Tools/abi/pkg_reference.py arm64 --online-editors
python3 -B Tools/abi/pkg_reference.py amd64 --online-editors
python3 Tools/run.py --packages --online --apps --fetch --smoke
python3 Tools/run.py --packages --online --apps --fetch --smoke --arch x86_64
python3 -B Tools/abi/pkg_reference.py arm64 --online-firefox
python3 -B Tools/abi/pkg_reference.py amd64 --online-firefox
python3 Tools/run.py --packages --online-firefox --apps --fetch --smoke
python3 Tools/run.py --packages --online-firefox --apps --fetch --smoke --arch x86_64
python3 Tools/run.py --packages --online-firefox --firefox-gui --fetch --smoke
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
expectations.

Run `make fetch-atf` once to verify both releases of FreeBSD's `tests.txz`
against pinned checksums. Run `make check-atf` to boot both SwiftBSD
package kernels and both GENERIC kernels and run selected unmodified
libc, libthr, librt, libutil, sys/file, sys/posixshm and sys/kern ATF
executables. Append `ACCEL=hvf` for Apple silicon and
`REFERENCE_FLAGS=--fetch` to allow the first reference media download.
The harness invokes the programs directly and checks each ATF result
file and exit status. It checks the exact cases and reasons for the
upstream expected failures in both mutex programs (PR 211802), both
sendfile byte-count copyouts (PR 232210) and regular-file creation via
mknod. The GENERIC UFS run also recognizes the upstream
getdirentries invalid-offset expected failure. SwiftBSD must pass that
case. Skips and unexpected failures fail the suite.

The December 18 comparison ran 833 unmodified cases per guest.
The 170 enrolled programs listed two additional amd64 cases,
`dir:telldir_leak` and `posixshm:largepage_pkru`. The unselected counts
include cases with missing kernel support, hardware requirements,
upstream skips or unreliable test fixtures. Other FreeBSD programs are
outside this inventory.

| Guest | Passed | Expected failures | Skipped | Unexpected failures | Unselected | Listed |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| SwiftBSD ARM64 | 828 | 5 | 0 | 0 | 93 | 926 |
| FreeBSD GENERIC ARM64 | 827 | 6 | 0 | 0 | 93 | 926 |
| SwiftBSD amd64 | 828 | 5 | 0 | 0 | 95 | 928 |
| FreeBSD GENERIC amd64 | 827 | 6 | 0 | 0 | 95 | 928 |

For example, `pdrfork:efault` can have the child race its parent for the
ATF result file. The native `processfork` probe independently checks
the failed copyout, child lifetime and installed descriptor. This does
not count as passing the upstream case.

The harness configures both loopback addresses on the reference
guests. Neither guest needs a network adapter. It runs permission cases
under UID and GID 65534, with a writable, root-owned test tree inside a
chroot for mkdir and unlink. It stages the release ATF shell runtime and pthread test helpers on the disposable
reference volume. For the dynamic loading tests, the reference loader
maps the missing absolute helper path to the same library extracted from
the pinned base archive. Guest programs remain unmodified.

Each successful run writes `.build/reference/atf-{swiftbsd,freebsd}-{arm64,amd64}.json`.
Run `python3 -B Tools/abi/atf.py compare` to compare those four reports
again. The comparison rejects missing, duplicated or unexpected cases
and unexplained differences. This selection covers part of FreeBSD's
Kyua suite.

Run `make inventory-atf` to list the cases in each enrolled binary on
FreeBSD GENERIC. The resulting `.build/reference/atf-inventory-*.json`
reports list unselected case names separately for each architecture.
After both runs, `python3 -B Tools/abi/atf.py matrix` rechecks the four
results and the original program listings, then writes
`.build/reference/atf-matrix.csv`. Each column covers one kernel and
architecture. An unselected case was listed by the release program.
A case marked `not_listed` was absent on that architecture.
They exclude programs outside the manifest. Listing a case does not run it.

## What the syscall tests cover

`make check-native` requires all 414 slots to appear in the combined
diagnostic guests, then boots stock FreeBSD with the 94 identical
programs from the ABI, local IPC, SCTP and pthread volumes.

`make check-reference` runs the ABI probes, the pthread workload and four
local IPC tests on each SwiftBSD architecture. It boots each stock
15.2-RELEASE GENERIC kernel from verified media in a disposable QEMU
snapshot, checks the SHA-256 of each test binary inside FreeBSD and requires
the same probe success markers and zero exit statuses. Omit
`REFERENCE_FLAGS=--fetch` after the first run. See the
[reference guide](Tools/abi/README.md#compare-real-kernels) for intentional
differences and instructions for rerunning one failing program.

`make check-threads80` and `make check-threads256` run a separate libthr
probe against the package desktop kernel and stock GENERIC on each CPU.
It starts 80 or 256 workers,
checks their thread IDs and thread-local state, wakes them together and
joins each one.

There are three different measurements. The [inventory](Tools/abi/coverage.md)
counts source paths across build profiles. `make observe-abi` reports calls
actually entered by a diagnostic ABI guest, including setup and shutdown.
The reference probes assert specific results, errors and side effects. A
single probe can use many calls, and a successful return can still hide an
untested error path.

On December 18, `make observe-all` exercised all 414 native FreeBSD 15.2
slots on both architectures. It combines the 88-program ABI image with
local IPC and SCTP boots, including the stock logging service. All programs
must pass before a report is accepted. The gate measures entry coverage.
It records the two indirect traps separately from their decoded operations
and attributes results only to the operations. Successful exec and exit
bypass the ordinary result path. Some tests deliberately request a rejected
operation or verify a specific error.

| CPU | Partial routes across profiles | Explicitly rejected | No route | Entered across the three boots | Returned a value at least once |
| --- | ---: | ---: | ---: | ---: | ---: |
| amd64 | 407 | 3 | 4 | 414 | 377 |
| arm64 | 404 | 3 | 7 | 414 | 374 |

For individual error and success flags, see the [runtime measurement guide](Tools/abi/README.md#measure-the-calls-the-abi-workload-reaches).
A call may have both flags. For example, some uses of `mmap` work while
other flags return an error.

Both stock kernels returned `ENOSYS` for the tested inputs to
`shmsys`, `__setugid`, `nnpfs_syscall` and `afs3_syscall`. The three
feed-forward clock calls also return `ENOSYS` on GENERIC. SwiftBSD's
opt-in FFCLOCK profile tests calibration, counter reads, privileged
estimate changes and child visibility. A reference kernel compiled with
FFCLOCK is still needed for the enabled comparison. FreeBSD arm64 also
returned `ENOSYS` for `break`, `semsys` and `msgsys`. The inventory
keeps these missing paths visible. The five `rctl_*` calls returned
`ENOSYS` in the default profile. The separate `make check-rctl` workload
passed on SwiftBSD and stock FreeBSD with accounting enabled on both CPUs.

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

The online Xfce smoke test opens Dillo and Xfce Terminal, refreshes the
guest catalogue, searches for fd-find and checks that the database
exceeds 16 MiB. It installs tree, jq and oniguruma, creates and reads
an archive with zip, and runs fd-find before and after a cold boot. A
terminal child installs Vim and Neovim and uses each to save a buffer
on `/data`. A second test waits for Xfce to focus each editor, types through
the virtual keyboard and saves with `ZZ`. Both boots check the four saved
files and a 33,554,434-byte file. After reboot the test also verifies
installed package checksums and removal of selected packages. The host
independently validates the snapshots.
Stock GENERIC uses a disposable UFS chroot and a PTY for the editor
comparison. That test does not run Xfce.

| Area | Exercised behavior and limits |
| --- | --- |
| Files and execution | Range copies, descriptor-relative paths, extended attributes, handle lookup and execution by descriptor. Volatile mounts support extended attributes, POSIX.1e ACLs, hard links, FIFOs, device node metadata and handle-based links. Device nodes created outside devfs return EOPNOTSUPP on open. Handles require root. Hard links require owner or root. Path-only descriptors support empty-path lookups. PTY path handles remain unsupported. EVFILT_VNODE covers NOTE_DELETE on volatile files. Descriptor execution is limited to ELF files. Chroot confines pathname and interpreter lookup. |
| Memory mapping | Package builds borrow whole pages of inline temporary files for private mappings until a write splits the page. Partial pages, fixed mappings, larger files and persistent files still use private snapshots. |
| Event queues | `EVFILT_SIGNAL` counts posted signals including ignored and blocked signals. `EVFILT_PROC` supports `NOTE_EXIT` with wait status, including children already in the zombie state. Fork tracking, exec and reap notifications remain unsupported. |
| SCTP | Four system calls support IPv4 loopback one-to-many sockets, association discovery, record delivery and peeloff in network profiles. Limits include 12 associations, 10 streams and 16 shared 4 KiB records. No external SCTP packets, multihoming or partial reliability. The stock comparison loads `sctp.ko`. |
| Process limits | The main stack starts at 2 MiB and can grow to 8 MiB. Regular file writes respect file size limits and signal `SIGXFSZ` when appropriate. Per-process and system page lock limits are enforced. |
| Shared descriptor tables | `rfork(RFPROC)` shares descriptors, directory state and umask. The tests cover duplication, unsharing, close-on-fork and exec. Blocked read, write, readv and writev calls on sockets and pipes retain their open descriptions across descriptor replacement. Socket-specific sendmsg and recvmsg calls lack that protection. The scheduler publishes changes between tasks on a single CPU. |
| Processes and signals | Thread-directed notifications, timed signal waits, process descriptors, fork, exit and resource accounting. The probes also cover orphan adoption, nested reaper signaling and subtree ID retention, session login names, process file and working directory reports, legacy thread creation, atomic credential changes and timer profiling. FIFO and round-robin scheduling require timer preemption. Some socket and event details in file reports remain unavailable. The system runs one CPU. `RFSPAWN` suspends all parent threads until child exit or exec. Nested loans and general `RFMEM` remain unsupported. |
| IPC | System V messages, semaphore operations and undo, shared pages across fork, POSIX semaphores and message queues. On package kernels, process-shared semaphores mapped through volatile files use inode generation and byte offset, including across different virtual addresses. System V supports eight segments and eight attachments per process. Shared anonymous mappings survive fork and partial unmap. They use the POSIX shared memory pool and support read and write access without a fixed address. The package desktop supports 128 POSIX shared memory objects. Both kinds grow within the physical frame budget there. Other profiles limit each object to 8 MiB and support 16 POSIX objects. A mapped object cannot shrink. Named local `SOCK_SEQPACKET` sockets and pairs support explicit record endings and `MSG_WAITALL`. Local stream and sequenced packet buffers can grow to 32 KiB. The kernel supports local socket timeouts and reports EOF through kqueue. Local stream and TCP sendfile accept regular files and POSIX shared memory. |
| Internet sockets | IPv4 TCP and UDP, plus isolated IPv6 loopback for TCP and UDP. Loopback datagrams up to 9,216 bytes support `MSG_TRUNC` and `MSG_PEEK`. Ethernet UDP payloads remain limited to 1,472 bytes. IPv6 routing and IPv4-mapped IPv6 sockets are unavailable. |
| Machine-specific operations | amd64 reads and sets per-thread FS and GS bases, including signal return and fork. ARM64 `sysarch(ARM64_GUARD_PAGE)` enforces branch targets on BTI-capable CPUs across fork and protection changes. SwiftBSD leaves the BTI auxiliary-vector bit clear. SVE state is unsupported and `ARM64_GET_SVE_VL` returns `EINVAL`. |
| Cooperative tracing | Single-threaded children may opt in with `PT_TRACE_ME`. The parent can follow forks, observe syscall arguments and results, read stopped child data, resume with the original signal or detach. This supports launching single-threaded commands with FreeBSD 15.2 `truss` and `truss -f`. Descriptor tracing requires `PD_PTRACE_CAP` and `CAP_PTRACE`. External attach, tracee memory writes, register access, stepping and arbitrary signal injection remain unsupported. |
| User tracing | A process can use `ktrace` to enable and clear its own `KTRFAC_USER` records. The `utrace` probe checks FreeBSD version 1 headers, thread IDs, exact payloads and error handling. Other facilities, inherited traces, tracing another process and clearing all users of a trace file remain unsupported. |
| Kernel discovery | FreeBSD `kldstat` enumerates the image and built-in components. Root can look up the four read-only kernel identity symbols. The built-in Swift `mac_ifoff` policy supports load and unload. External FreeBSD kernel modules cannot load. |
| Capability mode | The eight Capsicum entry points support mode entry, queries, monotonic descriptor rights and fcntl and ioctl limits. The probes cover inheritance, duplication, child process descriptors, descriptor-relative lookup and denial paths. The feature sysctls report API availability. Incomplete syscall and descriptor checks mean capability mode cannot yet be relied on for isolation. |
| Jails | Host root can create up to eight addressless jails. Tests run FreeBSD jail, jls, jexec and hostname, and check jail descriptors, membership, visibility and teardown. Attached guests have restricted read-only access and no network. Nested jails, VNET and general-purpose jailed services remain unsupported. |
| MAC | Default label query and rejection paths match the tested GENERIC settings. Optional Biba enforcement covers process and file labels, child inheritance and access checks. See `make check-biba`. |
| Swap | Root can enable and drain a dedicated 14 MiB RAM disk. No physical disk paging. |
| NFS and RPC | Service control, statistics, user mapping registration and a limited IPv4 loopback network lock manager. No mounted network filesystem or RPC TLS service. |
| Mounts | Up to eight root-only tmpfs or fdescfs mounts at supported scratch directories or `/mnt`. Temporary files share a bounded pool. The package desktop has 1,536 temporary entries, with dedicated data space for the first 128 and package cache storage for additional payloads. Up to 134 owners can have opaque extended attributes at once. No nested mounts, forced unmounts, remounts or executable mounts. Descriptor views support numeric enumeration and open with shared offsets. |
| Audit | Six BSM calls preserve process audit IDs, sessions, terminal IDs and masks. Privileged callers can open a trail, submit user BSM records, suspend, resume and disable logging. Writes are synchronous. Automatic kernel-event recording, audit pipes and most policy controls remain unsupported. |
| Accounting | FreeBSD `lastcomm` reads per-process exit records. Integral RSS and block I/O counters remain zero. Records are skipped when the bounded log fills. An optional RACCT profile adds process usage and thread denial rules. See [the accounting test](Tools/abi/README.md#resource-accounting). |
| Heap | On amd64, `break` grows into unoccupied pages and checks resource limits. Shrink preserves unrelated mappings and protected image pages. FreeBSD 15.2 arm64 returns `ENOSYS` for this slot. The ARM64 probe expects that result and the dispatch inventory still lists the slot as absent. |
| Asynchronous I/O | Regular-file operations and memory locking run on later kernel entries. The current implementation accepts up to 16 requests per process and eight vectors per request with `SIGEV_NONE`. |
| Time | POSIX timers, timer descriptors, per-thread and process CPU time, and privileged changes to the guest wall clock. NTP reads and bounded frequency adjustments work. Automatic phase discipline and PPS remain unsupported. Clock adjustments disappear on reboot. |

## Remaining interfaces

The [generated inventory](Tools/abi/coverage.md) has four missing native
routes on both CPUs and three more on ARM64. The stock probes returned
`ENOSYS` for those inputs. Three other calls implement only validation
and error paths. UFS1 attribute configuration, policy-specific MAC calls
and kernel RPC TLS upcalls require backends outside these profiles.

Package volumes support user and group quotas via `quotactl` on `/data`.
The package probe exercises 32-bit and 64-bit records against FreeBSD
GENERIC on UFS and SwiftBSD on both CPUs. Accounting uses 512-byte units
of logical file size. Initialize existing usage before enforcing limits.
Quota files persist, and require activation each boot. Active quota files
stay resident and are limited to 1 MiB on serial volumes and 128 MiB
on desktop volumes.

| Status | Native slots |
| --- | --- |
| No route on either CPU | `shmsys`, `__setugid`, `nnpfs_syscall`, `afs3_syscall` |
| No route on ARM64 only | `break`, `semsys`, `msgsys` |
| Validation and errors only | `extattrctl`, `mac_syscall`, `rpctls_syscall` |

Whiteouts and `undelete` work on volatile tmpfs. Union mounts and
persistent whiteouts are missing. Dynamic tmpfs supports extended
attributes. On read-only tmpfs, USER changes fail with `EROFS`.
Unjailed root can change SYSTEM attributes, as on FreeBSD 15.2 GENERIC.

## Remaining work, in priority order

| Area | Next acceptance test |
| --- | --- |
| ABI correctness | Compare upstream libc, libthr, syscall and POSIX tests against the same stock release on both CPUs. Include error paths, ioctl and sysctl layouts, signal restart, descriptors, resource usage and VM protection flags. |
| Security and users | Run Xfce and services as an unprivileged user. Check credential transitions, permission enforcement, Capsicum rights and capability mode with negative tests. Expand jail, auditing and isolation tests before exposing services. Treat all current guests as trusted. |
| VM and IPC | Run applications using shared mappings, POSIX and System V shared memory, robust process-shared mutexes and full kqueue filters. Stress teardown, descriptor reuse and memory pressure. |
| Persistent system | Boot a writable standard filesystem and recover after a forced shutdown. Verify cross-CPU mounts, fsync and rename ordering, ownership, links, timestamps, package install, upgrade and rollback. The [native boot profile](Arch/uefi/BSDINSTALL.md) remounts validated UFS2 and single-disk ZFS partitions on virtio and the amd64 [AHCI and NVMe drivers](Arch/uefi/INTEL.md) in QEMU. FreeBSD verifies persistent package files, hard links, directory moves, modes and sparse files. Full journal recovery, arbitrary pools and transactions, upgrades and physical PC validation remain open. |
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
