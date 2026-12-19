# FreeBSD 15.2-RELEASE sysctl inventory

The [guest probe](sysctls.py) runs the release `/sbin/sysctl` on FreeBSD GENERIC
mini-memstick media and on the SwiftBSD single-user base image under QEMU.
Each row counts names enumerated by `-aN`. A match requires the same type
in both `-at` walks. Untyped pairs lack at least one type in those walks.
Values, formats, permissions and write behavior need
separate tests. A name missing from a walk can still support direct lookup.

| Guest pair | vCPUs | FreeBSD | SwiftBSD | Match | Missing | Wrong type | Untyped pair | Extra |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| amd64 | 1 | 8740 | 175 | 175 | 8565 | 0 | 0 | 0 |
| arm64 | 1 | 8108 | 174 | 174 | 7934 | 0 | 0 | 0 |

## Matches by class and prefix

Each cell shows matches / FreeBSD names. Rows overlap. The `vm.uma`
allocator and `dev` device subtrees depend on the kernel and hardware.
Node and leaf counts use the FreeBSD type.

| Class or prefix | amd64 | arm64 |
| --- | ---: | ---: |
| Devices | 0 / 581 | 0 / 317 |
| Leaves | 147 / 7140 | 146 / 6605 |
| Leaves outside UMA and dev | 147 / 2543 | 146 / 2258 |
| Nodes | 28 / 1600 | 28 / 1503 |
| UMA zones | 0 / 5183 | 0 / 5144 |
| `compat` | 0 / 20 | 0 / 16 |
| `debug` | 0 / 317 | 0 / 292 |
| `dev` | 0 / 581 | 0 / 317 |
| `hw` | 15 / 489 | 14 / 328 |
| `kern` | 79 / 825 | 79 / 745 |
| `machdep` | 0 / 63 | 0 / 14 |
| `net` | 5 / 578 | 5 / 565 |
| `p1003_1b` | 0 / 26 | 0 / 26 |
| `security` | 25 / 116 | 25 / 116 |
| `sys` | 0 / 4 | 0 / 4 |
| `user` | 22 / 22 | 22 / 22 |
| `vfs` | 6 / 301 | 6 / 301 |
| `vm` | 23 / 5398 | 23 / 5362 |

## Gaps to investigate first

The optional direct `-it` probes returned these names on FreeBSD only.

- **amd64** `hw.clockrate`, `kern.boot_id`, `kern.domainname`, `kern.features.inet6`, `kern.hostid`, `kern.hostuuid`, `kern.ipc.somaxconn`, `security.bsd.see_other_uids`, `vm.vmtotal`
- **arm64** `kern.boot_id`, `kern.domainname`, `kern.features.inet6`, `kern.hostid`, `kern.hostuuid`, `kern.ipc.somaxconn`, `security.bsd.see_other_uids`, `vm.vmtotal`

Selected leaves missing from both SwiftBSD walks follow.

- **POSIX limits** `p1003_1b.pagesize`, `p1003_1b.sem_value_max`, `p1003_1b.aio_max`
- **Process tools** `kern.proc.all`, `kern.sched.topology_spec`, `hw.intrcnt`, `hw.intrnames`
- **IPC limits** `kern.ipc.maxsockets`, `kern.ipc.semmni`, `kern.ipc.semmsl`, `kern.ipc.maxpipekva`
- **Network stack** `net.inet.ip.forwarding`, `net.inet.tcp.sendspace`, `net.inet.tcp.recvspace`
- **Process visibility** `security.bsd.see_other_gids`, `security.bsd.see_jail_proc`, `security.jail.list`
- **VM accounting** `vm.stats.vm.v_cow_faults`, `vm.stats.vm.v_forks`, `vm.stats.vm.v_zfod`

## Reproduction and provenance

Follow the [sysctl comparison instructions](README.md) for both CPUs,
then run `python3 -B Tools/abi/sysctl_coverage.py`. Use `--log-dir` for
another capture directory and `--reference-dir` for reused stock logs.
Use `--check` to verify this report against the same captures.

The capture directory keeps `sysctl-coverage.json` with class, prefix and
type counts. `sysctl-missing.tsv`, `sysctl-different_type.tsv`,
`sysctl-untyped.tsv` and `sysctl-extra.tsv` list individual differences.
The following SHA-256 digests identify each binary and comparison TSV.

- **amd64** `/sbin/sysctl` `12c67d86572e8e259983be6f3af0d60efc715f36e1a162aed33bb907f5984316`
- **amd64** comparison `e9f1788a6c584caca2a10886db9767b63145dbc3c6764ad9f2bc9c48ae376a49`
- **arm64** `/sbin/sysctl` `b82a2ee755f600f70dc5019b4699808f7f262be43a68e909be3bc70d15ff9051`
- **arm64** comparison `2787d422d104250e8fbd3d2e1beaabeaac009035f6fe5184bb53081acf48d2a6`
