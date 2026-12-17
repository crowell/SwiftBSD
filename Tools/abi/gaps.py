"""Group observed, unsupported FreeBSD operations by syscall and executable."""
import argparse
from collections import defaultdict
import json
from pathlib import Path
import re

from freebsd import unpin

EVENT = re.compile(rb"\[abi-gap (0x[0-9a-f]{1,3}) (0x4e|0x2d) ([A-Za-z0-9_.-]{0,19})\]")
ERRORS = {78: "ENOSYS", 45: "EOPNOTSUPP"}


def observations(log, slots):
    callers = defaultdict(set)
    for match in EVENT.finditer(log):
        number, code, name = match.groups()
        number = int(number, 16)
        if number < 640:
            callers[number, int(code, 16)].add(name.decode("ascii") or "?")
    return [dict(number=n, name=slots[n][1] if n < len(slots) else "unknown",
                 error=ERRORS[e], programs=sorted(names))
            for (n, e), names in sorted(callers.items())]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("log", type=Path)
    parser.add_argument("--json", action="store_true")
    args = parser.parse_args()
    baseline = Path(__file__).with_name("baseline.json")
    release, _ = unpin(baseline.read_text(encoding="utf-8"))
    rows = observations(args.log.read_bytes(), release["slots"])
    if args.json:
        print(json.dumps(rows, indent=2))
    else:
        print("Observed unsupported operations (programs may have working fallbacks)")
        for row in rows:
            print(f"{row['number']:3} {row['name']:23} {row['error']:10} " + ", ".join(row["programs"]))
        if not rows:
            print("No gap markers found. Check that the guest used an ABI_GAPS kernel.")


if __name__ == "__main__":
    main()
