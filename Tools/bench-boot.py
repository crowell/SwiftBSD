"""Measure fresh QEMU processes and keep only fully verified FreeBSD logins."""
import argparse
from pathlib import Path
import re
import shutil
import statistics
import subprocess
import sys
import tempfile


ROOT = Path(__file__).resolve().parents[1]
TARGETS = {"arm64": ("smoke-system", "system.elf"),
           "x86_64": ("smoke-system-x86_64", "System.img")}


def run(make, target, baseline=None, *, tcg=False):
    # Only generated relative paths enter make and QEMU's comma-separated
    # options. Every sample gets the same freshly formatted empty disk.
    with tempfile.TemporaryDirectory(dir=ROOT / ".build", prefix="bench-") as work:
        folder = Path(work).relative_to(ROOT)
        kernel = ""
        if baseline is not None:
            kernel = folder / baseline.name
            shutil.copyfile(baseline, ROOT / kernel)
        command = [make, "-s", target, f"BENCH_KERNEL={kernel}", f"BENCH_DISK={folder}/data.raw"]
        if tcg:
            command.append("ACCEL=tcg")
        # Timing starts inside Tests/boot.py, after make has prepared the media.
        # Require the ordinary post-login smoke test to finish before scoring it.
        guest = subprocess.run(command, cwd=ROOT, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    times = re.findall(rb"QEMU to login in ([0-9]+\.[0-9]+)s", guest.stdout)
    if guest.returncode or len(times) != 1:
        sys.stderr.buffer.write(guest.stdout)
        raise SystemExit(f"{target} did not produce a verified login")
    return float(times[0])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--runs", type=int, default=3, help="boots per architecture and revision")
    parser.add_argument("--make", default="make")
    parser.add_argument("--baseline", type=Path,
                        help="interleave saved TCG system.elf and System.img with the current kernels")
    args = parser.parse_args()
    if args.runs < 1:
        parser.error("--runs must be positive")
    labels = ["current"]
    if args.baseline:
        for _, filename in TARGETS.values():
            if not (args.baseline / filename).is_file():
                parser.error(f"missing baseline kernel {args.baseline / filename}")
        labels.insert(0, "baseline")
    (ROOT / ".build").mkdir(exist_ok=True)
    results = {}
    for i in range(args.runs):
        for arch, (target, filename) in TARGETS.items():
            # Alternate the first revision to reduce load and thermal bias.
            for label in (labels if i % 2 == 0 else reversed(labels)):
                saved = args.baseline / filename if label == "baseline" else None
                seconds = run(args.make, target, saved, tcg=bool(args.baseline))
                key = f"{arch} {label}" if args.baseline else arch
                results.setdefault(key, []).append(seconds)
                print(f"{key} boot {i + 1}/{args.runs} reached login in {seconds:.2f}s", flush=True)
    for key, times in results.items():
        print(f"{key} median {statistics.median(times):.2f}s "
              f"(min {min(times):.2f}s, max {max(times):.2f}s)")


if __name__ == "__main__":
    main()
