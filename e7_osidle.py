#!/usr/bin/env python3
"""
E7 (ICSE 2027): common OS-idle floor + per-arm app-idle overhead.

Reads the measured no-app OS-idle baseline (results_os_idle/run*) and the three
load-sweep arms. Reports:
  * common OS-idle floor (host pkg_W), GSMP IQR-filtered, mean + 95% CI
  * each arm's app-deployed idle pkg_W and its delta over the OS floor
    (the "constant app overhead" the reviewer asks about)
  * dynamic_W and mJ/order recomputed over the COMMON floor, written to
    <arm>/summary_slo_osidle.csv  (alongside the own-idle summary_slo.csv)

Run from the repo dir:  python3 e7_osidle.py
"""
import csv
import math
import statistics as st
from pathlib import Path

from summarize_slo import run_power, iqr_keep, load_run, summarise_variant, FIELDS

HERE = Path(__file__).resolve().parent
OS_IDLE = HERE / "results_os_idle"
ARMS = {
    "polling": HERE / "results_load_polling",
    "event_persistent": HERE / "results_load_event_persistent",
    "event_nonpersistent": HERE / "results_load_event_nonpersistent",
}
T975 = {1: 12.706, 2: 4.303, 3: 3.182, 4: 2.776}


def ci95(xs):
    n = len(xs)
    m = st.mean(xs)
    if n < 2:
        return m, 0.0
    half = T975.get(n - 1, 1.96) * st.stdev(xs) / math.sqrt(n)
    return m, half


def os_floor():
    vals = [run_power(p)[0] for p in sorted(OS_IDLE.glob("run*/energy.jsonl"))]
    keep = iqr_keep(vals)
    kept = [vals[i] for i in keep]
    m, h = ci95(kept)
    return m, h, vals, kept


def main():
    floor, floor_ci, raw, kept = os_floor()
    print(f"OS-idle floor (no app):  raw runs = "
          f"{['%.3f' % v for v in raw]}")
    print(f"  IQR-kept {len(kept)}/{len(raw)} -> floor = {floor:.3f} W "
          f"(95% CI ±{floor_ci:.3f}); median(all)={st.median(raw):.3f}")
    print("=" * 78)

    print(f"\n{'arm':>20} | {'app-idle W':>10} | {'overhead vs OS floor':>20}")
    print("-" * 60)
    for arm, d in ARMS.items():
        s = summarise_variant(d / "idle")
        app_idle = s["pkg_mean_W"]
        print(f"{arm:>20} | {app_idle:>10.3f} | {app_idle - floor:>+18.3f} W")

    # recompute each arm's per-load summary over the COMMON floor
    print("\nWriting common-floor summaries (summary_slo_osidle.csv):")
    for arm, d in ARMS.items():
        rows = []
        for vdir in sorted(p for p in d.iterdir() if p.is_dir()):
            s = summarise_variant(vdir)
            if not s:
                continue
            dyn = s["pkg_mean_W"] - floor
            mj = (dyn * s["duration_s"] / s["orders"] * 1000
                  if s["orders"] and s["duration_s"] else "")
            rows.append({
                "variant": vdir.name, "users": s["users"],
                "n_runs": s["n_runs"], "n_kept": s["n_kept"],
                "n_dropped": s["n_dropped"],
                "pkg_mean_W": round(s["pkg_mean_W"], 3),
                "pkg_stdev_W": round(s["pkg_stdev_W"], 3),
                "pkg_median_W": round(s["pkg_median_W"], 3),
                "jvm_pkg_mean_W": round(s["jvm_pkg_mean_W"], 3),
                "core_mean_W": round(s["core_mean_W"], 3),
                "dram_mean_W": round(s["dram_mean_W"], 3),
                "dynamic_W": round(dyn, 3),
                "orders": int(s["orders"]) if s["orders"] else "",
                "mJ_per_order": round(mj, 1) if mj != "" else "",
                "p95_ms": s["p95_ms"] if s["p95_ms"] is not None else "",
                "max_ms": s["max_ms"] if s["max_ms"] is not None else "",
            })
        out = d / "summary_slo_osidle.csv"
        with open(out, "w", newline="") as f:
            w = csv.DictWriter(f, fieldnames=FIELDS)
            w.writeheader()
            w.writerows(rows)
        print(f"  ==> {out.relative_to(HERE)}  (floor={floor:.3f} W)")


if __name__ == "__main__":
    main()
