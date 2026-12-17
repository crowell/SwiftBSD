"""Match diagnostic guest syscall masks to every native FreeBSD release slot."""
import argparse
import json
from pathlib import Path
import re

import audit
from freebsd import unpin

HERE = Path(__file__).resolve().parent
EVENT = re.compile(rb"\[abi-mask (entered|value|errno|unsupported)((?: 0x[0-9a-f]{1,16}){10})\]")


def masks(log):
    result = {}
    for label, words in EVENT.findall(log):
        key = label.decode("ascii")
        if key in result:
            raise ValueError(f"duplicate {key} mask")
        result[key] = sum(int(word, 16) << (64 * i) for i, word in enumerate(words.split()))
    if set(result) != {"entered", "value", "errno", "unsupported"}:
        raise ValueError("incomplete syscall survey")
    if (result["value"] | result["errno"]) & ~result["entered"]:
        raise ValueError("completion without a syscall entry")
    if result["unsupported"] & ~result["errno"]:
        raise ValueError("unsupported syscall without errno")
    return result


def survey(arch, log):
    bits = masks(log)
    baseline, _ = unpin((HERE / "baseline.json").read_text(encoding="utf-8"))
    slots, _, alerts = audit.inventory(baseline, baseline, audit.dispatch(HERE.parents[1] / "Kernel"))
    if alerts:
        raise ValueError("\n".join(alerts))
    rows = []
    for slot in slots:
        if slot["group"] == "native":
            n = slot["number"]
            rows.append(dict(number=n, name=slot["name"], dispatch=slot["status"][arch],
                             **{key: bool(mask & (1 << n)) for key, mask in bits.items()}))
    return rows


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("arch", choices=audit.ARCHES)
    parser.add_argument("log", type=Path)
    parser.add_argument("--json", type=Path)
    args = parser.parse_args()
    rows = survey(args.arch, args.log.read_bytes())
    if args.json:
        args.json.write_text(json.dumps(dict(arch=args.arch, slots=rows), indent=2) + "\n")
    print(f"{args.arch} entered {sum(r['entered'] for r in rows)}/{len(rows)} native calls, "
          f"{sum(r['value'] for r in rows)} returned a value at least once")
    unsupported = [r["name"] for r in rows if r["unsupported"]]
    print(f"{args.arch} saw ENOSYS or EOPNOTSUPP for {', '.join(unsupported) or 'no native calls'}")


if __name__ == "__main__":
    main()
