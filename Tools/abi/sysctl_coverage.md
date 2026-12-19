# FreeBSD 15.2-RELEASE sysctl inventory

The [guest probe](sysctls.py) runs the release `/sbin/sysctl` on FreeBSD GENERIC
mini-memstick media and on the SwiftBSD single-user base image under QEMU.
Each row counts names enumerated by `-aN`. A match requires the same type
in both `-at` walks. Untyped pairs lack at least one type in those walks.
Values, formats, permissions and write behavior need
separate tests. A name missing from a walk can still support direct lookup.

| Guest pair | vCPUs | FreeBSD | SwiftBSD | Match | Missing | Wrong type | Untyped pair | Extra |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| amd64 | 1 | 8740 | 277 | 277 | 8463 | 0 | 0 | 0 |
| arm64 | 1 | 8108 | 274 | 274 | 7834 | 0 | 0 | 0 |

## Matches by class and prefix

Each cell shows matches / FreeBSD names. Rows overlap. The `vm.uma`
allocator and `dev` device subtrees depend on the kernel and hardware.
Node and leaf counts use the FreeBSD type.

| Class or prefix | amd64 | arm64 |
| --- | ---: | ---: |
| Devices | 0 / 581 | 0 / 317 |
| Leaves | 215 / 7140 | 212 / 6605 |
| Leaves outside UMA and dev | 215 / 2543 | 212 / 2258 |
| Nodes | 62 / 1600 | 62 / 1503 |
| UMA zones | 0 / 5183 | 0 / 5144 |
| `compat` | 0 / 20 | 0 / 16 |
| `debug` | 0 / 317 | 0 / 292 |
| `dev` | 0 / 581 | 0 / 317 |
| `hw` | 19 / 489 | 17 / 328 |
| `kern` | 129 / 825 | 129 / 745 |
| `machdep` | 4 / 63 | 3 / 14 |
| `net` | 5 / 578 | 5 / 565 |
| `p1003_1b` | 26 / 26 | 26 / 26 |
| `security` | 28 / 116 | 28 / 116 |
| `sys` | 0 / 4 | 0 / 4 |
| `user` | 22 / 22 | 22 / 22 |
| `vfs` | 6 / 301 | 6 / 301 |
| `vm` | 38 / 5398 | 38 / 5362 |

## Gaps to investigate first

The optional direct `-it` probes returned these names on FreeBSD only.

- **amd64** `kern.features.inet6`
- **arm64** `kern.features.inet6`

Selected leaves missing from both SwiftBSD walks follow.

- **Process tools** `kern.sched.topology_spec`, `hw.intrcnt`, `hw.intrnames`
- **IPC limits** `kern.ipc.maxsockets`, `kern.ipc.maxpipekva`
- **Network stack** `net.inet.ip.forwarding`, `net.inet.tcp.sendspace`, `net.inet.tcp.recvspace`
- **Process visibility** `security.jail.list`
- **VM accounting** `vm.stats.vm.v_cow_faults`, `vm.stats.vm.v_zfod`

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
- **amd64** comparison `a73788273c6964f7a6eccb3f458d161d3d9ed707ea5f57ed2c68c3ba393267e8`
- **arm64** `/sbin/sysctl` `b82a2ee755f600f70dc5019b4699808f7f262be43a68e909be3bc70d15ff9051`
- **arm64** comparison `db6534e2045554e862a55bb99d9d7a80dbab9b7b78af6357ff5c666007b2b092`
