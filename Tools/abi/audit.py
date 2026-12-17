#!/usr/bin/env python3
"""Compare a FreeBSD source tree to pinned ABIs and inventory SwiftBSD routes."""
import argparse
import json
from pathlib import Path
import re
import subprocess
import sys
from collections import Counter, defaultdict

from freebsd import MAX_SLOTS, category, changes, exported, pin, snapshot, unpin

HERE = Path(__file__).resolve().parent
ARCHES = {"amd64": "x86_64", "arm64": "arm64"}
# Only dispatch sites. A nested switch on ioctl commands, scheduler wakeups,
# errno values, etc. is not evidence of accepting a syscall number.
DISPATCH = {
    "Syscalls": {"dispatch", "trap"}, "Scheduler": {"runSlice"},
    "Credentials": {"call"}, "Filesystem": {"perform", "localCall"},
    "ProcessResources": {"call"}, "Signals": {"call"}, "StatFS": {"call"},
    "SystemInfo": {"call"},
}
# No success path even for valid inputs. Keep explicit denials and fallback
# errors separate from routes with potentially useful behavior.
DENIALS = {
    # There is no running network lock service or RPC TLS upcall producer.
    154: "nlm_syscall", 576: "rpctls_syscall",
    # SwiftBSD has no quota backend or configurable
    # attribute backing store. These routes perform VFS validation only.
    148: "quotactl", 355: "extattrctl",
    # FreeBSD GENERIC has no policies. These perform the ABI checks and
    # reject the operation until an applicable policy is available.
    385: "__mac_set_proc", 386: "__mac_get_fd", 387: "__mac_get_file",
    388: "__mac_set_fd", 389: "__mac_set_file", 394: "mac_syscall",
    410: "__mac_get_link", 411: "__mac_set_link",
}


def numbers(label):
    for item in label.split(" where ")[0].split(","):
        match = re.fullmatch(r"(\d+)(?:\s*\.\.\.\s*(\d+))?", item.strip())
        if not match:
            raise ValueError(f"unrecognized syscall case: {label}")
        start, end = int(match[1]), int(match[2] or match[1])
        if not start <= end < MAX_SLOTS:
            raise ValueError(f"invalid syscall range: {label}")
        yield from range(start, end + 1)


def routes(text, methods):
    """Match SwiftBSD's current line-oriented switch style. Preserve #if evidence."""
    guards, found = [], set()
    method = indent = None
    for line_no, raw in enumerate(text.splitlines(), 1):
        line = raw.partition("//")[0].strip()
        depth = len(raw) - len(raw.lstrip())
        if line.startswith("#if "):
            guards.append(line[4:])
        elif line.startswith("#elseif "):
            guards[-1] = line[8:]
        elif line == "#else":
            guards[-1] = "!(" + guards[-1] + ")"
        elif line == "#endif":
            guards.pop()
        func = re.search(r"\bfunc\s+(\w+)\s*\(", line)
        if func:
            method = func[1]
            indent = None
        if method not in methods:
            continue
        if method == "trap" and line == "if r.x8 == 0 || r.x8 == 198 {":
            cases = (0, 198)
        elif indent is None and line == "switch r.x8 {":
            indent = depth
            continue
        elif depth == indent and line.startswith("case "):
            if ":" not in line:
                raise ValueError(f"unsupported multiline case at {line_no}")
            cases = numbers(line[5:].split(":", 1)[0])
        else:
            if depth == indent and line == "}":
                indent = None
            continue
        found.add(method)
        for number in cases:
            yield number, line_no, tuple(guards)
    if methods - found:
        raise ValueError(f"no dispatch found in {sorted(methods - found)}")


def dispatch(kernel):
    result = {arch: defaultdict(list) for arch in ARCHES}
    for file, methods in DISPATCH.items():
        path = kernel / (file + ".swift")
        for n, line, guards in routes(path.read_text(encoding="utf-8"), methods):
            arches = set(ARCHES)
            for guard in guards:
                if "arch(" in guard:
                    if guard not in ("arch(arm64)", "arch(x86_64)"):
                        raise ValueError(f"review architecture guard {guard} at {path.name}:{line}")
                    arches &= {arch for arch, swift in ARCHES.items() if guard == f"arch({swift})"}
            for arch in arches:
                result[arch][n].append(dict(source=f"Kernel/{path.name}:{line}", guards=guards))
    return result


def inventory(live, release, evidence):
    totals = {arch: {"native": Counter(), "legacy": Counter()} for arch in evidence}
    slots, alerts = [], []
    for n, row in enumerate(live["slots"]):
        kind, name, digest = row
        group = category(row)
        status, sites = {}, {}
        for arch, routed in evidence.items():
            if n not in routed:
                label = "absent" if group != "placeholder" else "excluded"
            elif n >= len(release["slots"]) or row != release["slots"][n] or group == "placeholder":
                label = "review"
                alerts.append(f"{arch} route {n} has no matching release declaration")
            elif n in DENIALS:
                if name != DENIALS[n]:
                    raise ValueError(f"review denial policy at {n}")
                label = "rejected"
            else:
                label = "partial"
            status[arch] = label
            if group != "placeholder":
                totals[arch][group][label] += 1
            if n in routed:
                sites[arch] = routed[n]
        slots.append(dict(number=n, name=name, flags=kind, group=group, exported=exported(row),
                          declaration=digest, status=status, evidence=sites))
    for arch, routed in evidence.items():
        for n in sorted(routed):
            if n >= len(slots):
                alerts.append(f"{arch} route {n} exceeds SYS_MAXSYSCALL")
    return slots, totals, alerts


def human(report):
    print(f"Verified {len(report['slots'])} slots against syscall.h ({report['source']}).")
    for target, comparison in report["comparisons"].items():
        differences = comparison["changes"]
        print(f"{target} {comparison['commit'][:12]}   {len(differences)} changes")
        for change in differences:
            if "number" in change:
                def desc(row):
                    return f"{row[0]} {row[1]}" if row else "-"
                print(f"  {change['number']:3}  {desc(change['before'])} -> {desc(change['after'])}"
                      f"  ({', '.join(change['changed'])})")
            else:
                print(f"  aliases  {change['before']} -> {change['after']}")
    print("SwiftBSD dispatch evidence across all build profiles. No conformance inferred.")
    print("arch    class    total  partial  rejected  absent  review")
    for arch, classes in report["totals"].items():
        for group, counts in classes.items():
            print(f"{arch:7} {group:7} {sum(counts.values()):6} {counts['partial']:8}"
                  f" {counts['rejected']:9} {counts['absent']:7} {counts['review']:7}")
    for alert in report["alerts"]:
        print("Review:", alert)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("freebsd", type=Path, help="local FreeBSD source tree")
    parser.add_argument("--ref", help="local git revision instead of working files")
    parser.add_argument("--baseline", type=Path, default=HERE / "baseline.json")
    parser.add_argument("--expect", choices=("release", "current"), default="current")
    parser.add_argument("--check", action="store_true", help="fail on unexpected changes or unsafe routes")
    parser.add_argument("--json", action="store_true", help="emit all slots, statuses and evidence")
    parser.add_argument("--pin", type=Path, help="write a new reviewed snapshot to an unused path")
    parser.add_argument("--release-ref", default="release/15.2.0", help="release git ref for --pin")
    args = parser.parse_args()
    if args.pin:
        if args.check or args.json or not args.ref:
            parser.error("--pin requires --ref and cannot be combined with --check or --json")
        data = pin(snapshot(args.freebsd, args.release_ref), snapshot(args.freebsd, args.ref))
        with args.pin.open("x", encoding="utf-8") as output:
            output.write(data)
        return 0
    release, current = unpin(args.baseline.read_text(encoding="utf-8"))
    live = snapshot(args.freebsd, args.ref)
    comparisons = {target: dict(commit=base["commit"], changes=changes(base, live))
                   for target, base in (("release", release), ("current", current))}
    slots, totals, alerts = inventory(live, release, dispatch(HERE.parents[1] / "Kernel"))
    report = dict(schema=1, source=live["commit"] or "working tree", aliases=live["aliases"],
                  comparisons=comparisons, slots=slots, totals=totals, alerts=alerts)
    if args.json:
        print(json.dumps(report, indent=2, sort_keys=True))
    else:
        human(report)
    return int(bool(args.check and (comparisons[args.expect]["changes"] or alerts)))


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (ValueError, OSError, KeyError, IndexError, subprocess.CalledProcessError) as exc:
        print(f"ABI audit failed: {exc}", file=sys.stderr)
        sys.exit(2)
