#!/usr/bin/env python3
"""
Summarise the burstiness sweep (Experiment 3): energy + freshness per arrival
pattern, for one or both arms. Verifies that mean throughput is matched across
patterns (the whole point -- only the temporal concentration should differ).

Per setting (idle + each pattern) it reports, over the measurement window only:
  * pkg_mean_W   = sum(package_joules) / sum(elapsed_s)         (RAPL host total)
  * dynamic_W    = pkg_mean_W - idle pkg_mean_W                 (over the arm's own idle)
  * mJ_per_order = dynamic_W / fulfilled_rps * 1000
  * p95_ms,p99_ms= placed->fulfilled freshness (server-side latency.json)
  * fulfilled_rps= fulfilled orders / duration  (should ~= MEAN_RATE for every pattern)

Usage:
  python3 summarize_burst.py results_burst_polling [results_burst_event]
Writes <root>/summary_burst.csv for each root and prints a comparison if two given.
"""
import csv
import json
import statistics
import sys
from pathlib import Path

import make_summary as M   # reuse run_power()

FIELDS = ["setting", "pattern", "reps", "pkg_mean_W", "pkg_stdev_W", "dynamic_W",
          "fulfilled_rps", "mJ_per_order", "p95_ms", "p99_ms", "failures"]


def _load_json(p):
    try:
        return json.loads(Path(p).read_text())
    except Exception:
        return {}


def _locust_failures(csv_path):
    """Aggregated failure count from a locust *_stats.csv, or None."""
    try:
        with open(csv_path) as f:
            for row in csv.DictReader(f):
                if row.get("Name", "").strip() in ("Aggregated", ""):
                    fc = row.get("Failure Count")
                    if fc not in (None, ""):
                        return int(float(fc))
    except Exception:
        pass
    return None


def summarise_run(run_dir):
    """(pkg_W, fulfilled_n, p95, p99, failures, duration_s) for one run, or None."""
    ej = run_dir / "energy.jsonl"
    if not ej.is_file():
        return None
    pkg_w, _, _ = M.run_power(ej, skip_s=0)          # window already excludes warmup
    lat = _load_json(run_dir / "latency.json")
    meta = _load_json(run_dir / "meta.json")
    dur = float(meta.get("duration_s") or 0) or None
    return dict(
        pkg_w=pkg_w,
        n=int(lat.get("n", 0)),
        p95=lat.get("p95_ms"),
        p99=lat.get("p99_ms"),
        failures=_locust_failures(run_dir / "locust_stats.csv"),
        dur=dur,
    )


def summarise_setting(setting_dir):
    runs = [summarise_run(r) for r in sorted(setting_dir.glob("run*")) if r.is_dir()]
    runs = [r for r in runs if r]
    if not runs:
        return None
    pkg = [r["pkg_w"] for r in runs]
    durs = [r["dur"] for r in runs if r["dur"]]
    dur = statistics.mean(durs) if durs else None
    ns = [r["n"] for r in runs]
    p95 = [r["p95"] for r in runs if r["p95"] is not None]
    p99 = [r["p99"] for r in runs if r["p99"] is not None]
    fails = [r["failures"] for r in runs if r["failures"] is not None]
    return dict(
        reps=len(runs),
        pkg_mean=statistics.mean(pkg),
        pkg_stdev=statistics.stdev(pkg) if len(pkg) > 1 else 0.0,
        fulfilled_rps=(statistics.mean(ns) / dur) if dur else 0.0,
        p95=statistics.median(p95) if p95 else None,
        p99=statistics.median(p99) if p99 else None,
        failures=sum(fails) if fails else 0,
    )


def summarise_root(root):
    root = Path(root)
    settings = {}
    # idle first, then any pattern dirs (skip idle in the second pass)
    order = ["idle"] + sorted(d.name for d in root.iterdir()
                              if d.is_dir() and d.name != "idle")
    for name in order:
        sdir = root / name
        if not sdir.is_dir():
            continue
        s = summarise_setting(sdir)
        if s:
            settings[name] = s
    idle_w = settings.get("idle", {}).get("pkg_mean", 0.0)

    rows = []
    for name, s in settings.items():
        dyn = s["pkg_mean"] - idle_w
        rps = s["fulfilled_rps"]
        mj = (dyn / rps * 1000) if rps > 0 else 0.0
        rows.append({
            "setting": name,
            "pattern": name,
            "reps": s["reps"],
            "pkg_mean_W": round(s["pkg_mean"], 3),
            "pkg_stdev_W": round(s["pkg_stdev"], 3),
            "dynamic_W": round(dyn, 3),
            "fulfilled_rps": round(rps, 2),
            "mJ_per_order": round(mj, 1) if name != "idle" else "",
            "p95_ms": s["p95"] if s["p95"] is not None else "",
            "p99_ms": s["p99"] if s["p99"] is not None else "",
            "failures": s["failures"],
        })
    return rows


def main():
    if len(sys.argv) < 2:
        print(__doc__)
        sys.exit(1)
    roots = sys.argv[1:]
    all_rows = {}
    for root in roots:
        rows = summarise_root(root)
        out = Path(root) / "summary_burst.csv"
        with open(out, "w", newline="") as f:
            w = csv.DictWriter(f, fieldnames=FIELDS)
            w.writeheader()
            w.writerows(rows)
        all_rows[root] = rows
        print(f"\n==> {root}  -> {out}")
        print(f"    {'setting':<8} {'reps':>4} {'pkg_W':>8} {'dyn_W':>7} "
              f"{'rps':>6} {'mJ/ord':>8} {'p95':>7} {'p99':>7} {'fail':>5}")
        for r in rows:
            print(f"    {r['setting']:<8} {r['reps']:>4} {r['pkg_mean_W']:>8} "
                  f"{r['dynamic_W']:>7} {r['fulfilled_rps']:>6} "
                  f"{str(r['mJ_per_order']):>8} {str(r['p95_ms']):>7} "
                  f"{str(r['p99_ms']):>7} {r['failures']:>5}")
        # equal-mean check
        rps = [r["fulfilled_rps"] for r in rows if r["setting"] != "idle"]
        if rps:
            spread = (max(rps) - min(rps)) / (sum(rps) / len(rps)) * 100
            flag = "OK" if spread < 5 else "WARN: means differ"
            print(f"    [equal-mean check] fulfilled_rps spread = {spread:.1f}%  ({flag})")

    # polling-vs-event comparison if exactly two roots, keyed by setting
    if len(roots) == 2:
        a, b = roots
        ra = {r["setting"]: r for r in all_rows[a]}
        rb = {r["setting"]: r for r in all_rows[b]}
        print(f"\n==> comparison  ({a}  vs  {b})")
        print(f"    {'pattern':<8} {'dynW_a':>7} {'dynW_b':>7} "
              f"{'mJ_a':>8} {'mJ_b':>8} {'energy x':>9} {'p95_a':>7} {'p95_b':>7}")
        for name in [n for n in ra if n != "idle" and n in rb]:
            da, db = ra[name]["dynamic_W"], rb[name]["dynamic_W"]
            ma, mb = ra[name]["mJ_per_order"], rb[name]["mJ_per_order"]
            try:
                ratio = f"{max(ma, mb) / min(ma, mb):.2f}"
            except Exception:
                ratio = "-"
            print(f"    {name:<8} {da:>7} {db:>7} {str(ma):>8} {str(mb):>8} "
                  f"{ratio:>9} {str(ra[name]['p95_ms']):>7} {str(rb[name]['p95_ms']):>7}")


if __name__ == "__main__":
    main()
