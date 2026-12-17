#!/usr/bin/env python3
"""Flag oversized static Swift frames in ARM64 and amd64 desktop objects.

This is a regression check on LLVM's fixed-size prologues. It does not bound
dynamic stack allocations, interrupted routines or cumulative call depth.
"""
import argparse
import re
import subprocess
from pathlib import Path


def frames(assembly):
    label = re.compile(r"^[0-9a-f]+ <(.+)>:$")
    sub = re.compile(r"\bsubq\s+\$(0x[0-9a-f]+|\d+),\s*%rsp\b")
    arm = re.compile(r"\bsub\s+sp,\s*sp,\s*#(0x[0-9a-f]+|\d+)(,\s*lsl #12)?")
    stack = {}
    name = None
    for line in assembly.splitlines():
        if match := label.match(line):
            name = match[1]
            continue
        if name is None:
            continue
        # Count split AArch64 immediates as a single frame reservation.
        if match := sub.search(line):
            size = int(match[1], 0)
        elif match := arm.search(line):
            size = int(match[1], 0) << (12 if match[2] else 0)
        else:
            continue
        stack[name] = stack.get(name, 0) + size
    return stack


def check(objdump, obj, limit):
    disassembly = subprocess.check_output(
        [objdump, "-d", "--no-show-raw-insn", obj], text=True)
    found = frames(disassembly)
    if not found:
        raise SystemExit(f"{obj} contained no recognized frame reservations")
    print(f"{obj} largest fixed frame {max(found.values()):,} bytes")
    for name, size in found.items():
        if size > limit:
            print(f"{name} reserves {size:,} bytes (limit {limit:,})")
    return max(found.values()) <= limit


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--objdump", default="llvm-objdump")
    parser.add_argument("--limit", type=int, default=1024 * 1024)
    parser.add_argument("objects", nargs="+", type=Path)
    args = parser.parse_args()
    ok = [check(args.objdump, path, args.limit) for path in args.objects]
    raise SystemExit(0 if all(ok) else 1)


if __name__ == "__main__":
    main()
