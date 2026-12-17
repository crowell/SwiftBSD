"""Generate the human-readable FreeBSD release syscall inventory offline."""
import argparse
from pathlib import Path

import audit
from freebsd import unpin

HERE = Path(__file__).resolve().parent
TARGET = HERE / "coverage.md"


def render():
    release, _ = unpin((HERE / "baseline.json").read_text(encoding="utf-8"))
    kernel = HERE.parents[1] / "Kernel"
    slots, totals, alerts = audit.inventory(release, release, audit.dispatch(kernel))
    if alerts:
        raise SystemExit("\n".join(alerts))
    lines = [
        "# FreeBSD 15.2 syscall inventory",
        "",
        "This table shows Swift dispatch paths across all build profiles.",
        "A **partial** entry needs behavioral tests for each supported operation.",
        "A **rejected** entry explicitly declines the call. An **absent** entry",
        "has no recognized dispatch path. A profile can omit optional features.",
        "",
        "The [audit guide](README.md) explains the scan and its limitations.",
        "Use the [guest probes](../../Tests/abi) for behavioral checks. Run",
        "`python3 -B Tools/abi/coverage.py` from the repository root to regenerate.",
        "",
        "| Class | Architecture | Total | Partial | Rejected | Absent |",
        "| --- | --- | ---: | ---: | ---: | ---: |",
    ]
    for group in ("native", "legacy"):
        for arch in ("amd64", "arm64"):
            counts = totals[arch][group]
            lines.append(f"| {group} | {arch} | {sum(counts.values())} | "
                         f"{counts['partial']} | {counts['rejected']} | {counts['absent']} |")
    for group, heading in (("native", "Native calls"), ("legacy", "Compatibility calls")):
        lines.extend(["", f"## {heading}", "",
                      "| Slot | Name | amd64 | arm64 | Swift sources |",
                      "| ---: | --- | --- | --- | --- |"])
        for slot in slots:
            if slot["group"] != group:
                continue
            files = {item["source"].split(":")[0]
                     for items in slot["evidence"].values() for item in items}
            links = ", ".join(f"[{Path(f).stem}](../../{f})" for f in sorted(files))
            status = slot["status"]
            lines.append(f"| {slot['number']} | `{slot['name']}` | {status['amd64']} | "
                         f"{status['arm64']} | {links or '—'} |")
    return "\n".join(line.rstrip() for line in lines) + "\n"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--check", action="store_true", help="fail on a stale inventory")
    args = parser.parse_args()
    report = render()
    if args.check:
        if not TARGET.is_file() or report != TARGET.read_text(encoding="utf-8"):
            raise SystemExit("Run python3 -B Tools/abi/coverage.py and review the inventory changes")
    else:
        TARGET.write_text(report, encoding="utf-8")


if __name__ == "__main__":
    main()
