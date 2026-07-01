#!/usr/bin/env python3
"""
SLO sweep analysis (ICSE 2027, E1 at fixed load u100): the iso-SLO / freshness-
energy comparison of polling vs event.

The load sweep (Experiment 3) fixed the poll interval at 1000 ms and found
polling "winning" energy at high load -- but only by letting p95 latency balloon
to ~960 ms. This sweep instead fixes the LOAD (u100) and varies the *freshness
knob*: the polling poll interval (20..1000 ms), with the event system (persistent
/ nonpersistent durability) as the freshness-independent reference point.

Question (RQ3): holding the freshness SLO constant, which architecture is cheaper,
and is there a freshness threshold L* where the cheaper one changes? Polling traces
a power<->freshness curve (tighter interval = better p95, more power); the event
arm is freshness-independent (flat). The two curves cross at L*: TIGHTER than L*
event is both fresher AND cheaper (it Pareto-dominates polling there); LOOSER than
L* polling is cheaper but staler. This matches paper/experiment2.tex; here we add
the statistical rigor the paper's mean+-stdev table lacks (95% CI, Mann-Whitney U,
Cliff's delta) and locate L* by interpolation.

Method mirrors analyze_stats.py / summarize_slo.py (pure Python, no numpy):
  per run:  pkg_W            = sum(host.package_joules)/sum(elapsed_s)
            dynamic_W        = pkg_W - own-arm idle baseline (E7 own-idle method)
            mJ_per_order     = dynamic_W * duration_s / orders * 1000
  per cell: mean + 95% CI (Student-t)
  contrast: Mann-Whitney U (exact + normal approx) + Cliff's delta, event vs the
            tightest-freshness polling setting.

Baselines reproduce summary_slo.csv exactly (own-arm app-deployed idle):
  polling 13.286 W,  event 13.245 W.

Usage:  python3 analyze_slo.py [--csv slo_stats.csv]
"""
import argparse
import csv
import json
import statistics as st
from pathlib import Path

from analyze_stats import ci95, mann_whitney_u, cliffs_delta
from summarize_slo import run_power

HERE = Path(__file__).resolve().parent

# own-arm app-deployed idle baselines, identical to those behind summary_slo.csv
BASELINE = {"polling": 13.286, "event": 13.245}

POLL_ROOT = HERE / "results_slo_polling"
EVENT_ROOT = HERE / "results_slo_event"
# poll interval (ms) per polling variant -- the freshness knob
POLL_MS = {"slo20": 20, "slo50": 50, "slo100": 100, "slo200": 200,
           "slo500": 500, "slo1000": 1000}


def load_cell(vdir: Path, baseline: float):
    """Per-run records for one variant dir, with dynamic_W and mJ/order."""
    recs = []
    for ej in sorted(vdir.glob("run*/energy.jsonl")):
        pkg, _, _, _ = run_power(ej)
        rec = {"pkg_W": pkg, "dynamic_W": pkg - baseline,
               "orders": None, "duration_s": None, "p95_ms": None, "max_ms": None}
        lat = ej.parent / "latency.json"
        if lat.is_file():
            L = json.loads(lat.read_text())
            rec["orders"], rec["p95_ms"], rec["max_ms"] = L.get("n"), L.get("p95_ms"), L.get("max_ms")
        meta = ej.parent / "meta.json"
        if meta.is_file():
            rec["duration_s"] = json.loads(meta.read_text()).get("duration_s")
        if rec["orders"] and rec["duration_s"]:
            rec["mJ_order"] = rec["dynamic_W"] * rec["duration_s"] / rec["orders"] * 1000
        else:
            rec["mJ_order"] = None
        recs.append(rec)
    return recs


def cell_stats(recs):
    def col(k):
        return [r[k] for r in recs if r.get(k) is not None]
    out = {"n": len(recs), "orders": st.median(col("orders")) if col("orders") else None}
    for k in ("p95_ms", "pkg_W", "dynamic_W", "mJ_order"):
        xs = col(k)
        m, h = ci95(xs) if xs else (None, None)
        out[k + "_mean"], out[k + "_ci"] = m, h
    return out


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--csv", default="slo_stats.csv")
    args = ap.parse_args()

    # ---- load every cell ---------------------------------------------------
    poll = {}
    for v, ms in sorted(POLL_MS.items(), key=lambda kv: kv[1]):
        d = POLL_ROOT / v
        if d.is_dir():
            poll[v] = {"ms": ms, "recs": load_cell(d, BASELINE["polling"]),
                       "stats": cell_stats(load_cell(d, BASELINE["polling"]))}
    event = {}
    for v in ("persistent", "nonpersistent"):
        d = EVENT_ROOT / v
        if d.is_dir():
            recs = load_cell(d, BASELINE["event"])
            event[v] = {"recs": recs, "stats": cell_stats(recs)}

    print("SLO sweep @ load u100  |  baselines: polling=%.3fW  event=%.3fW (own-idle)"
          % (BASELINE["polling"], BASELINE["event"]))
    print("=" * 86)

    # ---- throughput parity check ------------------------------------------
    all_orders = ([s["stats"]["orders"] for s in poll.values()]
                  + [s["stats"]["orders"] for s in event.values()])
    lo, hi = min(all_orders), max(all_orders)
    print("Throughput parity: orders in [%d, %d]  spread=%.2f%%  (all cells same offered load)\n"
          % (lo, hi, (hi - lo) / lo * 100))

    # ---- the freshness <-> energy curve -----------------------------------
    hdr = f"{'cell':>11} {'poll_ms':>7} | {'p95_ms':>14} | {'dynamic_W':>15} | {'mJ/order':>15} | n"
    print("POLLING -- freshness/energy trade-off (tighter interval = better p95, more energy)")
    print(hdr); print("-" * len(hdr))
    for v, s in sorted(poll.items(), key=lambda kv: kv[1]["ms"]):
        st_ = s["stats"]
        print(f"{v:>11} {s['ms']:>7} | {st_['p95_ms_mean']:>6.0f} ±{st_['p95_ms_ci']:>5.0f} | "
              f"{st_['dynamic_W_mean']:>7.3f} ±{st_['dynamic_W_ci']:>5.3f} | "
              f"{st_['mJ_order_mean']:>7.1f} ±{st_['mJ_order_ci']:>5.1f} | {st_['n']}")
    print("\nEVENT -- freshness-independent reference (fulfils on arrival)")
    print(hdr); print("-" * len(hdr))
    for v, s in event.items():
        st_ = s["stats"]
        print(f"{v:>11} {'NA':>7} | {st_['p95_ms_mean']:>6.0f} ±{st_['p95_ms_ci']:>5.0f} | "
              f"{st_['dynamic_W_mean']:>7.3f} ±{st_['dynamic_W_ci']:>5.3f} | "
              f"{st_['mJ_order_mean']:>7.1f} ±{st_['mJ_order_ci']:>5.1f} | {st_['n']}")

    # ---- crossover L* (freshness threshold) on package power --------------
    # interpolate the achieved-p95 vs pkg_W polling curve to where it crosses
    # each flat event baseline. Curve is monotone: power rises as p95 falls.
    print("\n" + "=" * 86)
    print("CROSSOVER L* -- freshness SLO where the cheaper architecture switches")
    curve = sorted(((s["stats"]["p95_ms_mean"], s["stats"]["pkg_W_mean"])
                    for s in poll.values()), key=lambda t: t[0])  # by p95 asc

    def crossover(baseline_w):
        # find adjacent pair whose pkg_W straddles baseline_w; linear interp in log-p95
        import math
        for (p_lo, w_lo), (p_hi, w_hi) in zip(curve, curve[1:]):
            if (w_lo - baseline_w) * (w_hi - baseline_w) <= 0 and w_lo != w_hi:
                t = (baseline_w - w_lo) / (w_hi - w_lo)
                return math.exp(math.log(p_lo) + t * (math.log(p_hi) - math.log(p_lo)))
        return None

    for ev_name in ("persistent", "nonpersistent"):
        if ev_name not in event:
            continue
        bw = event[ev_name]["stats"]["pkg_W_mean"]
        L = crossover(bw)
        msg = f"~{L:.0f} ms" if L else "outside swept range"
        print(f"  vs event_{ev_name:>13} ({bw:.3f} W flat):  L* = {msg}")
    print("  Reading: at a freshness SLO TIGHTER than L* the event arm is cheaper")
    print("  (and fresher -> it Pareto-dominates polling); LOOSER than L*, polling wins.")

    # ---- significance at both ends of the freshness range -----------------
    print("\n" + "=" * 86)
    print("Significance (Mann-Whitney U + Cliff's d on mJ/order, event vs polling end-points)")
    print("  TIGHT end -- event should be cheaper (event wins the tight-SLO regime):")
    print("  LOOSE end -- polling should be cheaper (reproduces Exp1 at a 1 s SLO):")

    def contrast(label, ev_cell, po_cell):
        ea = [r["mJ_order"] for r in ev_cell["recs"] if r["mJ_order"] is not None]
        pb = [r["mJ_order"] for r in po_cell["recs"] if r["mJ_order"] is not None]
        U, p = mann_whitney_u(ea, pb)
        d, mag = cliffs_delta(ea, pb)
        sig = "*" if p < 0.05 else " "
        cheaper = "event" if st.mean(ea) < st.mean(pb) else "polling"
        ratio = max(st.mean(ea), st.mean(pb)) / min(st.mean(ea), st.mean(pb))
        print(f"    {label:<40} {st.mean(ea):>6.1f} vs {st.mean(pb):>6.1f} mJ/o "
              f"({cheaper} cheaper {ratio:.2f}x)  U={U:.1f} p={p:.4f}{sig} d={d:+.2f} ({mag})")

    for ev_name, ev_cell in event.items():
        if "slo20" in poll:
            contrast(f"event_{ev_name} vs polling@20ms (p95 27ms)", ev_cell, poll["slo20"])
    for ev_name, ev_cell in event.items():
        if "slo1000" in poll:
            contrast(f"event_{ev_name} vs polling@1000ms (p95 955ms)", ev_cell, poll["slo1000"])
    print("  (p is the normal-approx (continuity-corrected) two-sided value; with n=5 vs 5 and")
    print("   full separation the EXACT U-test p is 2/C(10,5)=0.0079. d=+/-1 = no overlap.)")

    # ---- CSV --------------------------------------------------------------
    rows = []
    for v, s in poll.items():
        st_ = s["stats"]
        rows.append({"arm": "polling", "cell": v, "poll_ms": s["ms"], "n": st_["n"],
                     "orders": int(st_["orders"]),
                     "p95_ms_mean": round(st_["p95_ms_mean"], 1), "p95_ms_ci": round(st_["p95_ms_ci"], 1),
                     "pkg_W_mean": round(st_["pkg_W_mean"], 3), "pkg_W_ci": round(st_["pkg_W_ci"], 3),
                     "dynamic_W_mean": round(st_["dynamic_W_mean"], 3), "dynamic_W_ci": round(st_["dynamic_W_ci"], 3),
                     "mJ_order_mean": round(st_["mJ_order_mean"], 1), "mJ_order_ci": round(st_["mJ_order_ci"], 1)})
    for v, s in event.items():
        st_ = s["stats"]
        rows.append({"arm": "event", "cell": v, "poll_ms": "NA", "n": st_["n"],
                     "orders": int(st_["orders"]),
                     "p95_ms_mean": round(st_["p95_ms_mean"], 1), "p95_ms_ci": round(st_["p95_ms_ci"], 1),
                     "pkg_W_mean": round(st_["pkg_W_mean"], 3), "pkg_W_ci": round(st_["pkg_W_ci"], 3),
                     "dynamic_W_mean": round(st_["dynamic_W_mean"], 3), "dynamic_W_ci": round(st_["dynamic_W_ci"], 3),
                     "mJ_order_mean": round(st_["mJ_order_mean"], 1), "mJ_order_ci": round(st_["mJ_order_ci"], 1)})
    fields = ["arm", "cell", "poll_ms", "n", "orders", "p95_ms_mean", "p95_ms_ci",
              "pkg_W_mean", "pkg_W_ci", "dynamic_W_mean", "dynamic_W_ci",
              "mJ_order_mean", "mJ_order_ci"]
    out = HERE / args.csv
    with open(out, "w", newline="") as f:
        w = csv.DictWriter(f, fieldnames=fields)
        w.writeheader(); w.writerows(rows)
    print(f"\n==> wrote {out}")


if __name__ == "__main__":
    main()
