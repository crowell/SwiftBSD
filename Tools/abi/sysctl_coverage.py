#!/usr/bin/env python3
"""Summarize both sysctls.py comparisons offline, retaining full gap lists locally."""
import argparse
from collections import Counter, defaultdict
import hashlib
import json
from pathlib import Path
import re
import sys

import sysctls


TARGET = Path(__file__).with_suffix(".md")
CPUS = ("amd64", "arm64")
STATES = ("same_type", "missing", "different_type", "untyped", "extra")
HEADER = "name\tFreeBSD -at\tSwiftBSD -at"
# Prefer direct lookups over examples chosen from the enumerated inventory.
FOCUS = (
    ("POSIX limits", "p1003_1b.pagesize p1003_1b.sem_value_max p1003_1b.aio_max"),
    ("Process tools", "kern.proc.all kern.sched.topology_spec hw.intrcnt hw.intrnames"),
    ("IPC limits", "kern.ipc.maxsockets kern.ipc.semmni kern.ipc.semmsl kern.ipc.maxpipekva"),
    ("Network stack", "net.inet.ip.forwarding net.inet.tcp.sendspace net.inet.tcp.recvspace"),
    ("Process visibility", "security.bsd.see_other_gids security.bsd.see_jail_proc security.jail.list"),
    ("VM accounting", "vm.stats.vm.v_cow_faults vm.stats.vm.v_forks vm.stats.vm.v_zfod"),
)


def guest(data, cpu):
    result = sysctls.transcript(data)
    count = int(sysctls.fields(result["named"])["hw.ncpu"])
    sysctls.verify(result, cpu, count)
    types = sysctls.fields(result["types"])
    names = {name: types.get(name, "") for name in result["names"]}
    direct = sysctls.fields(line for i in range(len(sysctls.OPTIONAL)) for line in result[f"extra{i}"])
    return names, direct, count


def load(cpu, logs, reference):
    stem = f"sysctls-{cpu}"
    stock = reference / f"{stem}-freebsd.log"
    stock_data = stock.read_bytes()
    free, probes, count = guest(stock_data, cpu)
    swift, other, ncpu = guest((logs / f"{stem}-swiftbsd.log").read_bytes(), cpu)
    if count != ncpu or count not in range(1, 5):
        raise ValueError(f"{cpu}: unexpected CPU counts {count}, {ncpu}")
    digest = re.findall(rb"^SHA256 \(/sbin/sysctl\) = ([a-f0-9]{64})\r?$", stock_data, re.M)
    if len(digest) != 1:
        raise ValueError(f"Expected one sysctl binary digest in {stock}")
    path = logs / f"{stem}.tsv"
    data = path.read_bytes()
    # A blank type is ambiguous. Use -aN for presence, and reject stale
    # comparisons assembled from a different architecture or kernel run.
    names = sorted(free.keys() | swift.keys())
    expected = [HEADER] + [f"{n}\t{free.get(n, '')}\t{swift.get(n, '')}" for n in names]
    if data.decode().splitlines() != expected:
        raise ValueError(f"{path} disagrees with the serial logs")
    summary, gaps = classify(free, swift)
    summary.update(cpus=count, release="15.2-RELEASE", profiles=["GENERIC", "single-user"],
                   sysctl_sha256=digest[0].decode(), tsv_sha256=hashlib.sha256(data).hexdigest(),
                   missing_direct=sorted(probes.keys() - other.keys()))
    return summary, gaps


def counts(group):
    return {state: group[state] for state in STATES}


def classify(free, swift):
    classes = defaultdict(Counter)
    prefixes = defaultdict(Counter)
    types = defaultdict(Counter)
    gaps = []
    for name in sorted(free.keys() | swift.keys()):
        a, b = free.get(name), swift.get(name)
        if a is None:
            state = "extra"
        elif b is None:
            state = "missing"
        elif not a or not b:
            state = "untyped"
        elif a != b:
            state = "different_type"
        else:
            state = "same_type"
        if state != "same_type":
            gaps.append((state, name, a, b))
        classes["All names"][state] += 1
        if a is not None:
            types[a][state] += 1
            if a:
                classes["Nodes" if a == "node" else "Leaves"][state] += 1
        parts = name.split(".", 2)
        prefixes[parts[0]][state] += 1
        if len(parts) == 3 or (len(parts) == 2 and "node" in (a, b)):
            prefixes[".".join(parts[:2])][state] += 1
        if name == "vm.uma" or name.startswith("vm.uma."):
            classes["UMA zones"][state] += 1
        elif parts[0] == "dev":
            classes["Devices"][state] += 1
        elif a and a != "node":
            classes["Leaves outside UMA and dev"][state] += 1
    return {group: {k: counts(v) for k, v in rows.items()} for group, rows in (
        ("classes", classes), ("prefixes", prefixes), ("freebsd_types", types))}, gaps


def render(reports, gaps):
    lines = [
        "# FreeBSD 15.2-RELEASE sysctl inventory", "",
        "The [guest probe](sysctls.py) runs the release `/sbin/sysctl` on FreeBSD GENERIC",
        "mini-memstick media and on the SwiftBSD single-user base image under QEMU.",
        "Each row counts names enumerated by `-aN`. A match requires the same type",
        "in both `-at` walks. Untyped pairs lack at least one type in those walks.",
        "Values, formats, permissions and write behavior need",
        "separate tests. A name missing from a walk can still support direct lookup.", "",
        "| Guest pair | vCPUs | FreeBSD | SwiftBSD | Match | Missing | Wrong type | Untyped pair | Extra |",
        "| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |",
    ]
    for cpu, report in reports.items():
        row = report["classes"]["All names"]
        total = sum(row.values())
        cells = [report["cpus"], total - row["extra"], total - row["missing"]] + [row[s] for s in STATES]
        lines.append(f"| {cpu} | " + " | ".join(map(str, cells)) + " |")
    lines += ["", "## Matches by class and prefix", "",
              "Each cell shows matches / FreeBSD names. Rows overlap. The `vm.uma`",
              "allocator and `dev` device subtrees depend on the kernel and hardware.",
              "Node and leaf counts use the FreeBSD type.", "",
              "| Class or prefix | amd64 | arm64 |", "| --- | ---: | ---: |"]
    for group in ("classes", "prefixes"):
        keys = sorted(set().union(*(r[group] for r in reports.values())))
        for key in keys:
            if key == "All names" or (group == "prefixes" and "." in key):
                continue
            cells = []
            for report in reports.values():
                row = report[group].get(key, Counter())
                cells.append(f"{row['same_type']} / {sum(row.values()) - row['extra']}")
            label = key if group == "classes" else f"`{key}`"
            lines.append(f"| {label} | " + " | ".join(cells) + " |")
    lines += ["", "## Gaps to investigate first", "",
              "The optional direct `-it` probes returned these names on FreeBSD only.", ""]
    for cpu, report in reports.items():
        direct = ", ".join(f"`{name}`" for name in report["missing_direct"])
        lines.append(f"- **{cpu}** {direct or 'No missing direct lookups.'}")
    common = set.intersection(*({name for state, name, a, _ in rows if state == "missing" and a and a != "node"}
                                for rows in gaps.values()))
    examples = []
    for domain, names in FOCUS:
        missing = [f"`{n}`" for n in names.split() if n in common]
        if missing:
            examples.append(f"- **{domain}** " + ", ".join(missing))
    if examples:
        lines += ["", "Selected leaves missing from both SwiftBSD walks follow.", "", *examples]
    for cpu, rows in gaps.items():
        differences = [(n, a, b) for state, n, a, b in rows if state == "different_type"]
        for name, a, b in differences[:5]:
            lines.append(f"- **{cpu} type mismatch** `{name}` is `{a}` on FreeBSD and `{b}` on SwiftBSD.")
    lines += ["", "## Reproduction and provenance", "",
              "Follow the [sysctl comparison instructions](README.md) for both CPUs,",
              "then run `python3 -B Tools/abi/sysctl_coverage.py`. Use `--log-dir` for",
              "another capture directory and `--reference-dir` for reused stock logs.",
              "Use `--check` to verify this report against the same captures.", "",
              "The capture directory keeps `sysctl-coverage.json` with class, prefix and",
              "type counts. `sysctl-missing.tsv`, `sysctl-different_type.tsv`,",
              "`sysctl-untyped.tsv` and `sysctl-extra.tsv` list individual differences.",
              "The following SHA-256 digests identify each binary and comparison TSV.", ""]
    for cpu, report in reports.items():
        lines += [f"- **{cpu}** `/sbin/sysctl` `{report['sysctl_sha256']}`",
                  f"- **{cpu}** comparison `{report['tsv_sha256']}`"]
    return "\n".join(lines) + "\n"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--log-dir", type=Path, default=sysctls.reference.CACHE)
    parser.add_argument("--reference-dir", type=Path)
    parser.add_argument("--report", type=Path, default=TARGET)
    parser.add_argument("--check", action="store_true")
    args = parser.parse_args()
    reports, gaps = {}, {}
    for cpu in CPUS:
        reports[cpu], gaps[cpu] = load(cpu, args.log_dir, args.reference_dir or args.log_dir)
        print(cpu, reports[cpu]["classes"]["All names"])
    text = render(reports, gaps)
    if args.check:
        if not args.report.is_file() or text != args.report.read_text():
            raise ValueError("Regenerate the sysctl coverage report with the same captures")
        return
    for state in STATES[1:]:
        lines = ["arch\t" + HEADER]
        for cpu, rows in gaps.items():
            lines.extend(f"{cpu}\t{n}\t{a or ''}\t{b or ''}" for reason, n, a, b in rows if reason == state)
        (args.log_dir / f"sysctl-{state}.tsv").write_text("\n".join(lines) + "\n")
    (args.log_dir / "sysctl-coverage.json").write_text(json.dumps(reports, indent=2, sort_keys=True) + "\n")
    args.report.write_text(text)


if __name__ == "__main__":
    try:
        main()
    except (OSError, KeyError, ValueError) as error:
        sys.exit(str(error))
