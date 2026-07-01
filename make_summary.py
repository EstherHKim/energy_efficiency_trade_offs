#!/usr/bin/env python3
"""
Aggregate per-run RAPL energy logs into one summary CSV per system
(polling / event), covering every workload condition.

Replicates the methodology of the original summary_all_conditions.csv:
  * skip the first WARMUP=30 s of each run (warmup, discarded)
  * per run:   power_W = sum(package_joules) / sum(elapsed_s)   (energy/time)
               (same for core / dram domains)
  * per condition: mean & sample-stdev across the REPS runs
  * dynamic_W = pkg_mean_W - baseline (u0 pkg_mean_W)
  * offered_rps: users / 10   (each Locust user issues 1 req / 10 s)
  * mJ_per_req = dynamic_W / offered_rps * 1000   (0 for the idle baseline)

Usage:  python3 make_summary.py
"""

import csv
import json
import statistics
from pathlib import Path

HERE = Path(__file__).resolve().parent
WARMUP_S = 30
CONDITIONS = ["u0", "u10", "u100", "u1000"]


def run_power(jsonl: Path, skip_s: int = WARMUP_S):
    """Return (pkg_W, core_W, dram_W) for one run, skipping warmup."""
    pkg_j = core_j = dram_j = elapsed = 0.0
    t0 = None
    with open(jsonl) as f:
        for line in f:
            line = line.strip().strip("\x00")
            if not line:
                continue
            try:
                r = json.loads(line)
            except json.JSONDecodeError:
                continue
            if t0 is None:
                t0 = r["timestamp"]
            if r["timestamp"] - t0 < skip_s:
                continue
            h = r["host"]
            pkg_j += h["package_joules"]
            core_j += h["core_joules"]
            dram_j += h["dram_joules"]
            elapsed += r["elapsed_s"]
    if elapsed == 0:
        raise ValueError(f"no post-warmup data in {jsonl}")
    return pkg_j / elapsed, core_j / elapsed, dram_j / elapsed


def summarise(results_dir: Path):
    rows = []
    per_cond = {}
    for cond in CONDITIONS:
        cdir = results_dir / cond
        if not cdir.is_dir():
            continue
        runs = sorted(cdir.glob("run*/energy.jsonl"))
        pkg, core, dram = [], [], []
        for run in runs:
            p, c, d = run_power(run)
            pkg.append(p)
            core.append(c)
            dram.append(d)
        per_cond[cond] = {
            "reps": len(runs),
            "pkg_mean": statistics.mean(pkg),
            "pkg_stdev": statistics.stdev(pkg) if len(pkg) > 1 else 0.0,
            "core_mean": statistics.mean(core),
            "dram_mean": statistics.mean(dram),
        }

    baseline = per_cond.get("u0", {}).get("pkg_mean", 0.0)
    for cond in CONDITIONS:
        if cond not in per_cond:
            continue
        s = per_cond[cond]
        users = int(cond[1:])
        offered_rps = users / 10.0
        dynamic_w = s["pkg_mean"] - baseline
        mj_per_req = (dynamic_w / offered_rps * 1000) if offered_rps > 0 else 0.0
        rows.append({
            "condition": cond,
            "offered_rps": round(offered_rps, 1),
            "reps": s["reps"],
            "pkg_mean_W": round(s["pkg_mean"], 3),
            "pkg_stdev_W": round(s["pkg_stdev"], 3),
            "core_mean_W": round(s["core_mean"], 3),
            "dram_mean_W": round(s["dram_mean"], 3),
            "dynamic_W": round(dynamic_w, 3),
            "mJ_per_req": round(mj_per_req, 1),
        })
    return rows


def write_csv(rows, out_path: Path):
    fields = ["condition", "offered_rps", "reps", "pkg_mean_W", "pkg_stdev_W",
              "core_mean_W", "dram_mean_W", "dynamic_W", "mJ_per_req"]
    with open(out_path, "w", newline="") as f:
        w = csv.DictWriter(f, fieldnames=fields)
        w.writeheader()
        w.writerows(rows)


def main():
    for system in ("polling", "event"):
        rdir = HERE / f"results_experiment_{system}"
        if not rdir.is_dir():
            print(f"  [skip] {rdir} not found")
            continue
        rows = summarise(rdir)
        out = rdir / "summary_all_conditions.csv"
        write_csv(rows, out)
        print(f"==> {system}: {out}")
        for r in rows:
            print(f"    {r['condition']:>6}  rps={r['offered_rps']:>5}  "
                  f"pkg={r['pkg_mean_W']:.3f}±{r['pkg_stdev_W']:.3f} W  "
                  f"dyn={r['dynamic_W']:+.3f} W  {r['mJ_per_req']:.1f} mJ/req")


if __name__ == "__main__":
    main()
