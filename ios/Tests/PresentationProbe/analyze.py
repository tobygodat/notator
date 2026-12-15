"""Inspect projection error and measured signal-to-presentation time separately."""
import argparse
import csv
import json
import math
from collections import Counter
from pathlib import Path


def summary(samples):
    if not samples:
        return "n/a"
    ordered = sorted(samples)
    return " / ".join(f"{ordered[round((len(ordered)-1)*q)]:.4f}" for q in (.05, .50, .95))


def classify(row):
    if not row.get("commit"):
        return "unsubmitted"
    if not row.get("release"):
        return "unreleased"
    if "presented" not in row:
        return "missing"
    if row["presented"] == 0:
        return "skipped"
    if not 0 < row["commit"] <= row["release"] <= row.get("gpuEnd", 0) <= row["presented"]:
        return "invalid"
    if not .008 < row["interval"] < .0087:
        return "off cadence"
    if row["release"] >= row["edge"]:
        return "late signal"
    if row["presented"] < row["edge"] - .00035:
        return "earlier than projected"
    if abs(row["presented"] - row["edge"]) <= .00035:
        return "hit"
    return "miss"


def probe(rows):
    print("Projected edge hits by actual signal lead. All times in ms, p05 / p50 / p95.")
    for mode in sorted({r["mode"] for r in rows}):
        group = [r for r in rows if r["mode"] == mode]
        print(mode, len(group), dict(Counter(map(classify, group))))
        controls = [r for r in group if r["leadMs"] >= 10]
        if controls:
            print("  10–12 ms control hits", sum(classify(r) == "hit" for r in controls), "/", len(controls))
        valid = [r for r in group if classify(r) in ("hit", "miss", "late signal", "earlier than projected")]
        near = [r for r in valid if .56 < (r["edge"]-r["release"])*1000 <= .82]
        if near:
            print("  GPU finished by projected edge in critical window",
                  sum(r["gpuEnd"] <= r["edge"] for r in near), "/", len(near), "valid")
            print("  critical window signal to presentation",
                  summary([(r["presented"]-r["release"])*1000 for r in near]))
        if not valid:
            print("No valid 120 Hz hardware presentations")
            continue
        delay = [(r["presented"] - r["release"])*1000 for r in valid]
        residuals = [math.remainder(r["presented"] - r["edge"], r["interval"])*1000 for r in valid]
        print("  phase residual", summary(residuals), "signal to presentation", summary(delay))
        print("  measured within 0.82 ms of signal", sum(d <= .82 for d in delay), "/", len(group))
        print("  signal to GPU end", summary([(r["gpuEnd"] - r["release"])*1000 for r in valid]))
        print("  GPU end to display", summary([(r["presented"] - r["gpuEnd"])*1000 for r in valid]))
        lower = 0
        for upper in (.3, .56, .82, 1.2, 2, 5, 8, math.inf):
            window = [r for r in group if r.get("release") and lower < 1000*(r["edge"]-r["release"]) <= upper]
            if window:
                print(f"  ({lower}, {upper}]  {sum(classify(r)=='hit' for r in window)}/{len(window)}")
            lower = upper


def historical(directory, bound):
    loops = json.loads((directory / "pencil36.json").read_text())
    writing = json.loads((directory / "pencil36b.json").read_text())
    period = loops["activeFrameDtMs"]["p50"]
    with (directory / "timing36.csv").open() as f:
        rows = [tuple(map(float, row)) for row in csv.reader(f)]
    work = [(s-a)*1e6 for a, _, _, s, ok in rows if ok and s >= a > 0]
    margin = [(d-s)*1000-period for a, d, _, s, ok in rows if ok and s >= a > 0]
    print("Loop releases", len(work), "work in us (p05 / p50 / p95)", summary(work))
    print("Estimated lead in ms at deadline minus one period", summary(margin))
    dt = writing["activeFrameDtMs"]["p50"]
    count = writing["continuousHandwritingFrames"]
    candidates = writing["pipeline"]["continuousUnderTarget"]
    print("Handwriting p50 after hypothetical one-period gain (ms)",
          round(writing["continuousLatestTouchToPresentedMs"]["p50"]-dt, 4))
    if dt + 8.33 <= 16.67:
        print("Majority required", count//2+1, "of at most", candidates, "one-period candidates")
    if bound:
        with bound.open() as f:
            trials = [tuple(map(float, row[:-1])) for row in csv.reader(f)]
        valid = [(p, d, touch) for mode, _, _, gesture, _, s, touch, d, _, p in trials
                 if 0 <= mode <= 3 and p >= s >= gesture >= touch > 0]
        print("Earlier .26 presentations", sum((d-p)*1000 > period/2 for p, d, _ in valid),
              "/", len(valid), "minimum touch to display (ms)",
              round(min((p-t)*1000 for p, _, t in valid), 4))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    source = parser.add_mutually_exclusive_group(required=True)
    source.add_argument("--probe", type=Path)
    source.add_argument("--archive", type=Path)
    parser.add_argument("--bound26", type=Path)
    args = parser.parse_args()
    if args.probe:
        probe(json.loads(args.probe.read_text()))
    else:
        historical(args.archive, args.bound26)
