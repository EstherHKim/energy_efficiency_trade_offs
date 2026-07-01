#!/usr/bin/env bash
# ─────────────────────────────────────────────────────────────────────────────
# E2 fix — re-measure the POLLING arm under the CANONICAL config.
#
# Why: the polling main load sweep (results_load_polling/, Jun 16) was collected
# with an OLDER harness (warmup_s=30, prewarm_s=180, work_iterations field
# absent) than the event arm and the refine cells, which use the current
# run_load_sweep.sh config (work_iterations=50000, warmup_s=60). The result is a
# ~2.3 W discontinuity in polling dynamic_W between the main (u10–u400) and
# refine (u250/300/350) batches — refine sits BELOW main u10, which is physically
# impossible. Throughput parity holds (orders scale, p95~955 ms), so it is a
# power-regime/config shift, not broken runs. The two batches therefore cannot be
# merged into a dynamic_W(load) crossover fit.
#
# Fix: re-run the ENTIRE polling sweep (incl. the refine loads) in ONE session,
# under today's canonical config, with its own time-adjacent idle baseline, into
# a FRESH dir. Event is already consistent (main + refine both new config), so
# only polling needs re-measuring.
#
# Needs: the SUT machine + interactive sudo (RAPL) + remote loadgen (basement200).
# Cost: 9 loads x 5 reps x (60+300+10)s + 180s prewarm ≈ 5 h.
#
# After it finishes:
#   python3 summarize_slo.py results_load_polling_newcfg
#   # then the E2 crossover fit (polling_newcfg vs event_persistent main+refine).
# ─────────────────────────────────────────────────────────────────────────────
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"

# Canonical config = run_load_sweep.sh defaults (work_iterations=50000,
# warmup=60, prewarm=180, poll=1000ms, persistent=true). Do NOT override them.
LOAD_LEVELS="${LOAD_LEVELS:-10 25 50 100 200 250 300 350 400}" \
MEASURE_IDLE="${MEASURE_IDLE:-1}" \
OUTROOT="${OUTROOT:-$HERE/results_load_polling_newcfg}" \
   exec "$HERE/run_load_sweep.sh" petstore-polling
