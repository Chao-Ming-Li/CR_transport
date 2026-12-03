#!/usr/bin/env python3
"""Compare the density outputs (*.bin) of two cr_solver runs (CUDA_PORT.md).

Usage: python3 compare.py REFERENCE_DIR OTHER_DIR [--tolerance 1e-11] [--bitwise]

Each *.bin file is the physical density of one isotope as raw float64 values.
For every file of REFERENCE_DIR it prints max|other - ref| / max|ref|, the number of
values that differ bitwise, and the number of negative values in each run.
Exit status 0 when every file exists in both runs, has the same size, and the worst
relative difference is <= tolerance (with --bitwise: every value is bitwise equal,
+0.0 and -0.0 included); 1 otherwise.
"""
import argparse
import pathlib
import sys

import numpy as np


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("reference", type=pathlib.Path)
    parser.add_argument("other", type=pathlib.Path)
    parser.add_argument("--tolerance", type=float, default=1e-11)
    parser.add_argument("--bitwise", action="store_true", help="require bitwise equal values")
    args = parser.parse_args()

    files = sorted(args.reference.glob("*.bin"))
    if not files:
        print(f"no *.bin files in {args.reference}")
        return 1
    ok = True
    worst = 0.0
    total_differ = 0
    print(f"{'file':<12} {'max rel diff':>12} {'differ':>10} {'values':>10} {'neg ref':>8} {'neg other':>9}")
    for path in files:
        other_path = args.other / path.name
        if not other_path.exists():
            print(f"{path.name:<12} missing in {args.other}")
            ok = False
            continue
        a = np.fromfile(path, dtype=np.float64)
        b = np.fromfile(other_path, dtype=np.float64)
        if a.shape != b.shape:
            print(f"{path.name:<12} size differs: {a.size} vs {b.size} values")
            ok = False
            continue
        scale = np.max(np.abs(a)) if a.size else 0.0
        diff = np.max(np.abs(b - a)) if a.size else 0.0
        relative = diff / scale if scale > 0 else diff
        if not np.isfinite(relative):
            ok = False
        differ = int(np.count_nonzero(a.view(np.uint64) != b.view(np.uint64)))
        worst = max(worst, relative)
        total_differ += differ
        print(f"{path.name:<12} {relative:12.2e} {differ:10d} {a.size:10d} {int(np.sum(a < 0)):8d} {int(np.sum(b < 0)):9d}")
    for path in sorted(args.other.glob("*.bin")):
        if not (args.reference / path.name).exists():
            print(f"{path.name:<12} only in {args.other}")
            ok = False
    if args.bitwise:
        ok = ok and total_differ == 0
        print(f"{total_differ} values differ bitwise (bitwise required): {'PASS' if ok else 'FAIL'}")
    else:
        ok = ok and worst <= args.tolerance
        print(f"worst relative difference {worst:.2e} (tolerance {args.tolerance:.0e}): {'PASS' if ok else 'FAIL'}")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
