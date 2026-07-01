#!/usr/bin/env python3
"""
Per-cell RAPL summary using ONLY clean runs.

A run is "contaminated" if, within its measurement window (after the 30 s
warmup), the energy trace contains an interactive developer-tool process
(claude / codex / chatgpt / vscode-server). The measurement harness itself
(rapl_measure.py python, tmux) is expected and does NOT count as contamination.

For each cell we report: total runs, clean runs, and the clean-run mean host
package power (energy/time over the post-warmup window), matching make_summary.py.
"""
import json
import statistics
import sys
from pathlib import Path

WARMUP_S = 30
CONTAM = ("claude", "codex", "chatgpt", "vscode-server")


def analyse_run(jsonl: Path):
    """Return (pkg_W, core_W, dram_W, clean_bool) for one run over the
    post-warmup window, or None if no post-warmup data."""
    pkg_j = core_j = dram_j = elapsed = 0.0
    t0 = None
    clean = True
    with open(jsonl, errors="replace") as f:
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
            if r["timestamp"] - t0 < WARMUP_S:
                continue  # warmup, discarded
            # in-window
            if any(tok in line for tok in CONTAM):
                clean = False
            h = r["host"]
            pkg_j += h["package_joules"]
            core_j += h["core_joules"]
            dram_j += h["dram_joules"]
            elapsed += r["elapsed_s"]
    if elapsed == 0:
        return None
    return pkg_j / elapsed, core_j / elapsed, dram_j / elapsed, clean


def summarise_cell(cell_dir: Path):
    runs = sorted(cell_dir.glob("run*"))
    tot = 0
    clean_pkg = []
    for rd in runs:
        j = rd / "energy.jsonl"
        if not j.exists():
            continue
        tot += 1
        res = analyse_run(j)
        if res is None:
            continue
        pkg, core, dram, clean = res
        if clean:
            clean_pkg.append(pkg)
    if clean_pkg:
        m = statistics.mean(clean_pkg)
        sd = statistics.stdev(clean_pkg) if len(clean_pkg) > 1 else 0.0
    else:
        m = sd = float("nan")
    return tot, len(clean_pkg), m, sd


def main():
    root = Path(sys.argv[1])
    cells = sorted([d for d in root.iterdir() if d.is_dir()])
    print(f"\n### {root.name}")
    print(f"{'cell':<10}{'tot':>5}{'clean':>7}{'pkg_W(clean)':>15}{'sd':>8}")
    for c in cells:
        if not any(c.glob("run*")):
            continue
        tot, nclean, m, sd = summarise_cell(c)
        print(f"{c.name:<10}{tot:>5}{nclean:>7}{m:>15.3f}{sd:>8.3f}")


if __name__ == "__main__":
    main()
