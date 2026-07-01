#!/usr/bin/env python3
"""
Aggregate the SLO-sweep RAPL + latency logs into one summary CSV per variant.

Layout consumed (produced by run_slo_sweep.sh):
    <outroot>/<variant>/run<N>/energy.jsonl   RAPL log, measurement window only
    <outroot>/<variant>/run<N>/latency.json   {n, p50_ms, p95_ms, max_ms, ...}
    <outroot>/<variant>/run<N>/meta.json      {users, duration_s, setting, ...}

GSMP-conformant analysis (Mancebo et al. 2021, phases V--VI):
  * per run:   pkg_W = sum(host.package_joules) / sum(elapsed_s)   (energy/time)
               jvm_pkg_W = same, attributed to the WildFly JVM by cpu_share
  * outlier validation (A5.1): drop runs whose pkg_W falls outside
               [Q1 - 1.5*IQR, Q3 + 1.5*IQR]  (needs >= 4 runs; else kept as-is)
  * per variant: standard stats (mean, sample-stdev) AND robust stat (median)
  * dynamic_W  = pkg_mean - baseline ; baseline is the duration-adjusted idle
               package power (--baseline-w, or an 'idle'/'u0' variant if present)
  * energy/order (the GSMM energy-efficiency factor, inverted):
               mJ_per_order = dynamic_W * duration_s / orders * 1000
               where orders = latency.n (fulfilled in the window)
  * freshness: p95 / max placed-to-fulfilled latency (median across kept runs)

Usage:  python3 summarize_slo.py results_slo_event [results_slo_polling ...]
                                  [--baseline-w 16.3]
        (no args -> both results_slo_event and results_slo_polling if present)
"""

import argparse
import csv
import json
import statistics
from pathlib import Path

HERE = Path(__file__).resolve().parent
# Match the WildFly standalone JVM among the per-process RAPL records.
JVM_MARKER = "org.jboss.as.standalone"
IDLE_NAMES = {"idle", "u0", "baseline"}


def run_power(jsonl: Path):
    """Return (pkg_W, core_W, dram_W, jvm_pkg_W) for one run over the whole file."""
    pkg_j = core_j = dram_j = jvm_j = elapsed = 0.0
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
            for p in r.get("processes", []):
                if JVM_MARKER in (p.get("cmdline") or ""):
                    jvm_j += p.get("package_joules", 0.0)
    if elapsed == 0:
        raise ValueError(f"no data in {jsonl}")
    return pkg_j / elapsed, core_j / elapsed, dram_j / elapsed, jvm_j / elapsed


def iqr_keep(values):
    """Indices to keep after the GSMP IQR outlier rule. Needs >= 4 points."""
    if len(values) < 4:
        return list(range(len(values)))
    q1, _, q3 = statistics.quantiles(values, n=4)
    iqr = q3 - q1
    lo, hi = q1 - 1.5 * iqr, q3 + 1.5 * iqr
    return [i for i, v in enumerate(values) if lo <= v <= hi]


def load_run(run_dir: Path):
    pkg, core, dram, jvm = run_power(run_dir / "energy.jsonl")
    rec = {"pkg_W": pkg, "core_W": core, "dram_W": dram, "jvm_pkg_W": jvm,
           "orders": None, "p95_ms": None, "max_ms": None, "duration_s": None,
           "users": None}
    lat = run_dir / "latency.json"
    if lat.is_file():
        L = json.loads(lat.read_text())
        rec["orders"] = L.get("n")
        rec["p95_ms"] = L.get("p95_ms")
        rec["max_ms"] = L.get("max_ms")
    meta = run_dir / "meta.json"
    if meta.is_file():
        M = json.loads(meta.read_text())
        rec["duration_s"] = M.get("duration_s")
        rec["users"] = M.get("users")
    return rec


def summarise_variant(vdir: Path):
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
        "jvm_pkg_mean_W": statistics.mean(col("jvm_pkg_W")) if col("jvm_pkg_W") else 0.0,
        "core_mean_W": statistics.mean(col("core_W")),
        "dram_mean_W": statistics.mean(col("dram_W")),
        "p95_ms": statistics.median(col("p95_ms")) if col("p95_ms") else None,
        "max_ms": max(col("max_ms")) if col("max_ms") else None,
        "orders": statistics.median(col("orders")) if col("orders") else None,
        "duration_s": statistics.median(col("duration_s")) if col("duration_s") else None,
        "users": kept[0]["users"],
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
        mj_per_order = None
        if dynamic_w is not None and s["orders"] and s["duration_s"]:
            mj_per_order = dynamic_w * s["duration_s"] / s["orders"] * 1000
        rows.append({
            "variant": name,
            "users": s["users"],
            "n_runs": s["n_runs"],
            "n_kept": s["n_kept"],
            "n_dropped": s["n_dropped"],
            "pkg_mean_W": round(s["pkg_mean_W"], 3),
            "pkg_stdev_W": round(s["pkg_stdev_W"], 3),
            "pkg_median_W": round(s["pkg_median_W"], 3),
            "jvm_pkg_mean_W": round(s["jvm_pkg_mean_W"], 3),
            "core_mean_W": round(s["core_mean_W"], 3),
            "dram_mean_W": round(s["dram_mean_W"], 3),
            "dynamic_W": round(dynamic_w, 3) if dynamic_w is not None else "",
            "orders": int(s["orders"]) if s["orders"] else "",
            "mJ_per_order": round(mj_per_order, 1) if mj_per_order is not None else "",
            "p95_ms": s["p95_ms"] if s["p95_ms"] is not None else "",
            "max_ms": s["max_ms"] if s["max_ms"] is not None else "",
        })
    return rows, baseline


FIELDS = ["variant", "users", "n_runs", "n_kept", "n_dropped",
          "pkg_mean_W", "pkg_stdev_W", "pkg_median_W", "jvm_pkg_mean_W",
          "core_mean_W", "dram_mean_W", "dynamic_W", "orders", "mJ_per_order",
          "p95_ms", "max_ms"]


def main():
    ap = argparse.ArgumentParser(description="Summarise SLO-sweep energy/latency logs.")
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
                  f"p95={r['p95_ms']}ms  {r['mJ_per_order']} mJ/order")


if __name__ == "__main__":
    main()
