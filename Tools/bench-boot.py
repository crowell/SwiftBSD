"""Measure fresh QEMU processes and keep only fully verified FreeBSD logins."""
import argparse
from pathlib import Path
import re
import statistics
import subprocess
import sys


def run(make, target):
    # Timing starts inside Tests/boot.py, after make has prepared the media.
    # Require the ordinary post-login smoke test to finish before scoring it.
    guest = subprocess.run([make, "-s", target], cwd=Path(__file__).resolve().parents[1],
                           stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    times = re.findall(rb"QEMU to login in ([0-9]+\.[0-9]+)s", guest.stdout)
    if guest.returncode or len(times) != 1:
        sys.stderr.buffer.write(guest.stdout)
        raise SystemExit(f"{target} did not produce a verified login")
    return float(times[0])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--runs", type=int, default=3, help="boots per architecture")
    parser.add_argument("--make", default="make")
    args = parser.parse_args()
    if args.runs < 1:
        parser.error("--runs must be positive")
    targets = {"arm64": "smoke-system", "x86_64": "smoke-system-x86_64"}
    results = {arch: [] for arch in targets}
    for i in range(args.runs):
        for arch, target in targets.items():
            seconds = run(args.make, target)
            results[arch].append(seconds)
            print(f"{arch} boot {i + 1}/{args.runs} reached login in {seconds:.2f}s", flush=True)
    for arch, times in results.items():
        print(f"{arch} median {statistics.median(times):.2f}s "
              f"(min {min(times):.2f}s, max {max(times):.2f}s)")


if __name__ == "__main__":
    main()
