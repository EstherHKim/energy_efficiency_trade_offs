#!/usr/bin/env python3
"""
E1 post-run analysis: locate the iso-SLO crossover from the 2D grid.

For each load u<N> it reads the polling interval sweep and the event baselines
(produced by run_isoslo_grid.sh -> summarize_slo.py per OUTROOT), then:
  * picks the polling setting whose ACHIEVED p95 is closest to (>=) the event p95
    (i.e. polling tuned to the same freshness the event system delivers), and
  * compares mJ/order there: event_better if event mJ/order < matched polling.
The crossover load is the smallest N at which polling stops being more expensive
at equal freshness.

Run after: for N in <loads>; do
              python3 summarize_slo.py results_isoslo_u${N}_polling \
                                       results_isoslo_u${N}_event ; done
Usage:  python3 isoslo_crossover.py [--loads 50 100 200 400]
"""
import argparse
import csv
from pathlib import Path

HERE = Path(__file__).resolve().parent


def read_summary(csv_path: Path):
    if not csv_path.is_file():
        return []
    with open(csv_path) as f:
        return list(csv.DictReader(f))


def fnum(x):
    try:
        return float(x)
    except (TypeError, ValueError):
        return None


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--loads", nargs="*", type=int, default=[50, 100, 200, 400])
    args = ap.parse_args()

    print(f"{'load':>5} | {'event p95':>9} {'event mJ/o':>10} | "
          f"{'poll@SLO':>9} {'poll p95':>8} {'poll mJ/o':>9} | winner")
    print("-" * 78)
    crossover = None
    for n in args.loads:
        prows = read_summary(HERE / f"results_isoslo_u{n}_polling" / "summary_slo.csv")
        erows = read_summary(HERE / f"results_isoslo_u{n}_event" / "summary_slo.csv")
        prows = [r for r in prows if r["variant"] != "idle"]
        erows = [r for r in erows if r["variant"] != "idle"]
        if not prows or not erows:
            print(f"{n:>5} | (missing summary — run summarize_slo.py first)")
            continue
        # event reference: persistent if present else first
        ev = next((r for r in erows if r["variant"] == "persistent"), erows[0])
        ev_p95, ev_mj = fnum(ev["p95_ms"]), fnum(ev["mJ_per_order"])
        # polling setting whose achieved p95 is the smallest one still >= event p95
        # (tightest interval that meets the same freshness); fall back to min p95.
        cand = [r for r in prows if fnum(r["p95_ms"]) is not None]
        meet = [r for r in cand if fnum(r["p95_ms"]) >= ev_p95]
        pick = min(meet, key=lambda r: fnum(r["p95_ms"])) if meet \
            else min(cand, key=lambda r: fnum(r["p95_ms"]))
        po_p95, po_mj = fnum(pick["p95_ms"]), fnum(pick["mJ_per_order"])
        winner = "event" if (po_mj is not None and ev_mj is not None and ev_mj < po_mj) else "polling"
        if winner == "polling" and crossover is None:
            crossover = n
        print(f"{n:>5} | {ev_p95:>9.0f} {ev_mj:>10.1f} | "
              f"{pick['variant']:>9} {po_p95:>8.0f} {po_mj:>9.1f} | {winner}")
    print("-" * 78)
    print(f"iso-SLO crossover load N*: "
          f"{crossover if crossover else 'none in range (event wins throughout)'}")


if __name__ == "__main__":
    main()
