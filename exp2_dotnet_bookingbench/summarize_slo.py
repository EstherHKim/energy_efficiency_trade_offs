#!/usr/bin/env python3
"""
Aggregate BookingBench SLO-sweep RAPL + latency logs into summary CSV.

Layout (produced by run_slo_sweep.sh):
    <outroot>/<setting>/run<N>/energy.jsonl   RAPL log, full window
    <outroot>/<setting>/run<N>/latency.json   latency stats from remote client
    <outroot>/<setting>/run<N>/meta.json      {users, duration_s, setting, ...}

GSMP-conformant analysis:
  * per run:   pkg_W = sum(host.package_joules) / sum(elapsed_s)
  * outliers: IQR rule [Q1 - 1.5*IQR, Q3 + 1.5*IQR]
  * per setting: mean/stdev, dynamic_W = pkg_mean - baseline
  * energy/booking: mJ_per_booking = dynamic_W * duration_s / bookings * 1000
  * freshness: p95 from latency.json

Usage:  python3 summarize_slo.py results_slo_event [results_slo_polling ...]
                                  [--baseline-w 13.2]
        (no args -> both results_slo_event and results_slo_polling if present)
"""

import argparse
import csv
import json
import statistics
from pathlib import Path

HERE = Path(__file__).resolve().parent
IDLE_NAMES = {"idle", "u0", "baseline"}


def run_power(jsonl: Path):
    """Return (pkg_W, core_W, dram_W) for one run over the whole file."""
    pkg_j = core_j = dram_j = elapsed = 0.0
    with open(jsonl) as f:
        for line in f:
            line = line.strip().strip("\x00")
            if not line:
                continue
            try:
                r = json.loads(line)
            except json.JSONDecodeError:
                continue
            h = r["host"]
            pkg_j += h["package_joules"]
            core_j += h["core_joules"]
            dram_j += h["dram_joules"]
            elapsed += r["elapsed_s"]
    if elapsed == 0:
        raise ValueError(f"no data in {jsonl}")
    return pkg_j / elapsed, core_j / elapsed, dram_j / elapsed


def iqr_keep(values):
    """Indices to keep after the GSMP IQR outlier rule. Needs >= 4 points."""
    if len(values) < 4:
        return list(range(len(values)))
    q1, _, q3 = statistics.quantiles(values, n=4)
    iqr = q3 - q1
    lo, hi = q1 - 1.5 * iqr, q3 + 1.5 * iqr
    return [i for i, v in enumerate(values) if lo <= v <= hi]


def load_run(run_dir: Path):
    """Load metrics from a single run directory."""
    pkg, core, dram = run_power(run_dir / "energy.jsonl")
    rec = {
        "pkg_W": pkg, "core_W": core, "dram_W": dram,
        "bookings": None, "p95_ms": None, "max_ms": None,
        "duration_s": None, "users": None
    }

    lat = run_dir / "latency.json"
    if lat.is_file():
        try:
            L = json.loads(lat.read_text())
            # Extract from latency JSON (BookingBench client format)
            if "confirmed" in L:
                rec["bookings"] = L.get("confirmed")
            elif "n" in L:
                rec["bookings"] = L.get("n")
            elif "bookings_fulfilled" in L:
                rec["bookings"] = L.get("bookings_fulfilled")
            # Freshness: p95_ms or p95Ms
            rec["p95_ms"] = L.get("p95_ms") or L.get("p95Ms")
            rec["max_ms"] = L.get("max_ms") or L.get("maxMs")
        except:
            pass

    meta = run_dir / "meta.json"
    if meta.is_file():
        try:
            M = json.loads(meta.read_text())
            rec["duration_s"] = M.get("duration_s")
            rec["users"] = M.get("users")
        except:
            pass

    return rec


def summarise_variant(vdir: Path):
    """Summarise all runs in a variant directory."""
    runs = sorted(vdir.glob("run*/energy.jsonl"))
    recs = [load_run(r.parent) for r in runs]
    if not recs:
        return None

    pkg = [r["pkg_W"] for r in recs]
    keep = iqr_keep(pkg)
    kept = [recs[i] for i in keep]

    def col(key):
        return [r[key] for r in kept if r[key] is not None]

    pk = col("pkg_W")
    out = {
        "n_runs": len(recs),
        "n_kept": len(kept),
        "n_dropped": len(recs) - len(kept),
        "pkg_mean_W": statistics.mean(pk),
        "pkg_stdev_W": statistics.stdev(pk) if len(pk) > 1 else 0.0,
        "pkg_median_W": statistics.median(pk),
        "core_mean_W": statistics.mean(col("core_W")),
        "dram_mean_W": statistics.mean(col("dram_W")),
        "p95_ms": statistics.median(col("p95_ms")) if col("p95_ms") else None,
        "max_ms": max(col("max_ms")) if col("max_ms") else None,
        "bookings": statistics.median(col("bookings")) if col("bookings") else None,
        "duration_s": statistics.median(col("duration_s")) if col("duration_s") else None,
        "users": kept[0]["users"] if kept else None,
    }
    return out


def resolve_baseline(outroot: Path, per_variant: dict, cli_w):
    """Duration-adjusted idle package power, in W. CLI overrides an idle variant."""
    if cli_w is not None:
        return float(cli_w)
    for name, s in per_variant.items():
        if name.lower() in IDLE_NAMES:
            return s["pkg_mean_W"]
    return None


def summarise_root(outroot: Path, cli_baseline):
    """Summarise all variants in an outroot directory."""
    variants = sorted(p for p in outroot.iterdir() if p.is_dir())
    per_variant = {}
    for v in variants:
        s = summarise_variant(v)
        if s:
            per_variant[v.name] = s
    if not per_variant:
        return None, None

    baseline = resolve_baseline(outroot, per_variant, cli_baseline)

    rows = []
    for name, s in per_variant.items():
        dynamic_w = (s["pkg_mean_W"] - baseline) if baseline is not None else None
        mj_per_booking = None
        if dynamic_w is not None and s["bookings"] and s["duration_s"]:
            mj_per_booking = dynamic_w * s["duration_s"] / s["bookings"] * 1000
        rows.append({
            "variant": name,
            "users": s["users"],
            "n_runs": s["n_runs"],
            "n_kept": s["n_kept"],
            "n_dropped": s["n_dropped"],
            "pkg_mean_W": round(s["pkg_mean_W"], 3),
            "pkg_stdev_W": round(s["pkg_stdev_W"], 3),
            "pkg_median_W": round(s["pkg_median_W"], 3),
            "core_mean_W": round(s["core_mean_W"], 3),
            "dram_mean_W": round(s["dram_mean_W"], 3),
            "dynamic_W": round(dynamic_w, 3) if dynamic_w is not None else "",
            "bookings": int(s["bookings"]) if s["bookings"] else "",
            "mJ_per_booking": round(mj_per_booking, 1) if mj_per_booking is not None else "",
            "p95_ms": s["p95_ms"] if s["p95_ms"] is not None else "",
            "max_ms": s["max_ms"] if s["max_ms"] is not None else "",
        })
    return rows, baseline


FIELDS = ["variant", "users", "n_runs", "n_kept", "n_dropped",
          "pkg_mean_W", "pkg_stdev_W", "pkg_median_W",
          "core_mean_W", "dram_mean_W", "dynamic_W", "bookings", "mJ_per_booking",
          "p95_ms", "max_ms"]


def main():
    ap = argparse.ArgumentParser(description="Summarise BookingBench SLO-sweep energy/latency logs.")
    ap.add_argument("outroots", nargs="*", help="results_slo_* directories")
    ap.add_argument("--baseline-w", type=float, default=None,
                    help="idle package power (W) for dynamic-energy subtraction")
    args = ap.parse_args()

    roots = [Path(p) for p in args.outroots]
    if not roots:
        roots = [HERE / "results_slo_event", HERE / "results_slo_polling"]

    for root in roots:
        if not root.is_dir():
            print(f"  [skip] {root} not found")
            continue
        rows, baseline = summarise_root(root, args.baseline_w)
        if not rows:
            print(f"  [skip] {root}: no run data")
            continue
        out = root / "summary_slo.csv"
        with open(out, "w", newline="") as f:
            w = csv.DictWriter(f, fieldnames=FIELDS)
            w.writeheader()
            w.writerows(rows)
        bl = f"{baseline:.3f} W" if baseline is not None else "none (dynamic/mJ blank)"
        print(f"==> {root.name}: {out}   baseline={bl}")
        for r in rows:
            print(f"    {r['variant']:>10}  pkg={r['pkg_mean_W']:.3f}±{r['pkg_stdev_W']:.3f} W "
                  f"(kept {r['n_kept']}/{r['n_runs']})  "
                  f"p95={r['p95_ms']}ms  {r['mJ_per_booking']} mJ/booking")


if __name__ == "__main__":
    main()
