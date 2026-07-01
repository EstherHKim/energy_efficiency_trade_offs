#!/usr/bin/env python3
"""
E4 (ICSE 2027): statistical rigor for the load sweep, on existing data only.

For each load level it compares polling vs event (persistent and nonpersistent)
on per-run *dynamic package power* and *energy per order*, and reports:
  * mean and 95% CI (Student-t, small-sample) per arm/load
  * Mann-Whitney U (exact U + normal approx with continuity correction)
  * Cliff's delta effect size (and its qualitative magnitude)

Pure-Python (no numpy/scipy). Per-run values are recomputed from energy.jsonl
and latency.json with the same conventions as summarize_slo.py:
  dynamic_W   = pkg_W(run) - mean pkg_W of the arm's idle/ baseline runs
  mJ/order    = dynamic_W * duration_s / orders * 1000

Usage:  python3 analyze_stats.py            # both event arms vs polling
        python3 analyze_stats.py --csv stats.csv
"""
import argparse
import csv
import json
import math
import statistics as st
from itertools import combinations
from pathlib import Path

from summarize_slo import run_power  # reuse the exact power integration

HERE = Path(__file__).resolve().parent
ARMS = {
    "polling": HERE / "results_load_polling",
    "event_persistent": HERE / "results_load_event_persistent",
    "event_nonpersistent": HERE / "results_load_event_nonpersistent",
}
LOADS = [10, 25, 50, 100, 200, 400]
# Student-t two-sided 0.975 critical values by df (n-1). n=5 -> df=4 -> 2.776.
T975 = {1: 12.706, 2: 4.303, 3: 3.182, 4: 2.776, 5: 2.571, 6: 2.447,
        7: 2.365, 8: 2.306, 9: 2.262, 10: 2.228, 12: 2.179, 15: 2.131}


def arm_runs(arm_dir: Path, variant: str):
    """List of per-run dicts {pkg_W, orders, duration_s} for one variant dir."""
    vdir = arm_dir / variant
    out = []
    for ej in sorted(vdir.glob("run*/energy.jsonl")):
        pkg, _, _, _ = run_power(ej)
        rec = {"pkg_W": pkg, "orders": None, "duration_s": None}
        lat = ej.parent / "latency.json"
        if lat.is_file():
            rec["orders"] = json.loads(lat.read_text()).get("n")
        meta = ej.parent / "meta.json"
        if meta.is_file():
            rec["duration_s"] = json.loads(meta.read_text()).get("duration_s")
        out.append(rec)
    return out


def ci95(xs):
    n = len(xs)
    m = st.mean(xs)
    if n < 2:
        return m, 0.0
    sd = st.stdev(xs)
    t = T975.get(n - 1, 1.96)
    half = t * sd / math.sqrt(n)
    return m, half


def mann_whitney_u(a, b):
    """Exact U and normal-approx two-sided p (continuity-corrected). Small n ok."""
    na, nb = len(a), len(b)
    # rank all values, average ties
    pooled = sorted([(v, "a") for v in a] + [(v, "b") for v in b])
    ranks = [0.0] * len(pooled)
    i = 0
    while i < len(pooled):
        j = i
        while j + 1 < len(pooled) and pooled[j + 1][0] == pooled[i][0]:
            j += 1
        r = (i + j) / 2.0 + 1  # average rank, 1-based
        for k in range(i, j + 1):
            ranks[k] = r
        i = j + 1
    ra = sum(r for r, (_, g) in zip(ranks, pooled) if g == "a")
    ua = ra - na * (na + 1) / 2.0
    ub = na * nb - ua
    u = min(ua, ub)
    mu = na * nb / 2.0
    sigma = math.sqrt(na * nb * (na + nb + 1) / 12.0)
    z = (abs(u - mu) - 0.5) / sigma if sigma > 0 else 0.0
    p = math.erfc(z / math.sqrt(2))  # two-sided normal approx
    return u, p


def cliffs_delta(a, b):
    """delta in [-1,1]; >0 means a tends to exceed b."""
    gt = sum(1 for x in a for y in b if x > y)
    lt = sum(1 for x in a for y in b if x < y)
    d = (gt - lt) / (len(a) * len(b))
    ad = abs(d)
    mag = ("negligible" if ad < 0.147 else "small" if ad < 0.33
           else "medium" if ad < 0.474 else "large")
    return d, mag


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--csv", default="load_sweep_stats.csv")
    args = ap.parse_args()

    # baselines: mean idle pkg_W per arm
    baseline = {}
    per_arm = {}
    for arm, d in ARMS.items():
        idle = arm_runs(d, "idle")
        baseline[arm] = st.mean([r["pkg_W"] for r in idle]) if idle else 0.0
        per_arm[arm] = {}
        for u in LOADS:
            runs = arm_runs(d, f"u{u}")
            for r in runs:
                r["dynamic_W"] = r["pkg_W"] - baseline[arm]
                r["mJ_order"] = (r["dynamic_W"] * r["duration_s"] / r["orders"] * 1000
                                 if r["orders"] and r["duration_s"] else None)
            per_arm[arm][u] = runs

    print("Idle baselines (mean pkg_W):  " +
          "  ".join(f"{a}={baseline[a]:.3f}W" for a in ARMS))
    print("=" * 92)

    rows = []
    for metric in ("dynamic_W", "mJ_order"):
        print(f"\n### metric = {metric}")
        for u in LOADS:
            print(f"\n  load u{u}")
            for arm in ARMS:
                xs = [r[metric] for r in per_arm[arm][u] if r[metric] is not None]
                m, h = ci95(xs)
                print(f"    {arm:>20}: {m:8.3f}  95%CI ±{h:.3f}  (n={len(xs)})")
                rows.append({"metric": metric, "load": u, "arm": arm,
                             "mean": round(m, 4), "ci95_half": round(h, 4),
                             "n": len(xs)})
            # pairwise polling vs each event arm
            for a, b in [("polling", "event_persistent"),
                         ("polling", "event_nonpersistent")]:
                xa = [r[metric] for r in per_arm[a][u] if r[metric] is not None]
                xb = [r[metric] for r in per_arm[b][u] if r[metric] is not None]
                U, p = mann_whitney_u(xa, xb)
                d, mag = cliffs_delta(xa, xb)
                sig = "*" if p < 0.05 else " "
                print(f"      {a} vs {b:>20}: U={U:.1f} p={p:.4f}{sig} "
                      f"Cliff_d={d:+.2f} ({mag})")
                rows.append({"metric": metric, "load": u, "arm": f"{a}_vs_{b}",
                             "mean": "", "ci95_half": "", "n": "",
                             "U": U, "p_two_sided": round(p, 4),
                             "cliffs_delta": round(d, 3), "magnitude": mag})

    out = HERE / args.csv
    fields = ["metric", "load", "arm", "mean", "ci95_half", "n",
              "U", "p_two_sided", "cliffs_delta", "magnitude"]
    with open(out, "w", newline="") as f:
        w = csv.DictWriter(f, fieldnames=fields, extrasaction="ignore")
        w.writeheader()
        w.writerows(rows)
    print(f"\n==> wrote {out}")


if __name__ == "__main__":
    main()
