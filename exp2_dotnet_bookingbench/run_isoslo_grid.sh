#!/usr/bin/env bash
# =============================================================================
# BookingBench iso-SLO 2D grid: offered load × freshness SLO.
#
# Mirrors petstore/Petstore_event run_isoslo_grid.sh.
# Calls run_slo_sweep.sh with different USERS values to map the energy landscape
# at equal freshness across different load levels.
#
#   results_isoslo_u<N>_polling/  slo<L>/ + idle/
#   results_isoslo_u<N>_event/    persistent/ nonpersistent/ + idle/
#
# Usage:
#   ./run_isoslo_grid.sh                    # defaults
#   LOADS="50 100" SLO_LEVELS="200 100 50" REPS=5 ./run_isoslo_grid.sh
# =============================================================================
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SWEEP="$HERE/run_slo_sweep.sh"

# Config (env-overridable). Mirrors Petstore Experiment 2 protocol exactly.
LOADS="${LOADS:-50 100 200 400}"
export SLO_LEVELS="${SLO_LEVELS:-1000 500 200 100 50 20}"
export EVENT_VARIANTS="${EVENT_VARIANTS:-persistent nonpersistent}"
export REPS="${REPS:-5}"
export WARMUP="${WARMUP:-60}"
export DURATION="${DURATION:-300}"   # Petstore tex reports 300s; defaults msg says 180s
export MEASURE_IDLE="${MEASURE_IDLE:-1}"

[ -x "$SWEEP" ] || { echo "run_slo_sweep.sh not found/executable: $SWEEP"; exit 1; }

echo "Acquiring sudo for RAPL ..."; sudo -v || { echo "sudo required"; exit 1; }
( while true; do sudo -n true; sleep 50; done ) & KA=$!
trap 'kill "$KA" 2>/dev/null || true' EXIT

echo "==> iso-SLO grid: loads=[$LOADS] x SLO=[$SLO_LEVELS]  reps=$REPS dur=${DURATION}s"
START=$(date +%s)
for N in $LOADS; do
  for CTX in polling event; do
    OUT="$HERE/results_isoslo_u${N}_${CTX}"
    echo; echo "──> load u$N | $CTX  ->  $OUT"
    USERS="$N" OUTROOT="$OUT" "$SWEEP" "$CTX" \
      || { echo "!! sweep failed: u$N $CTX (continuing)"; }
  done
done
echo; echo "==> iso-SLO grid done in $(( ($(date +%s)-START)/60 )) min"
echo "    Analyse each: python3 summarize_slo.py results_isoslo_u<N>_polling results_isoslo_u<N>_event"
echo "    Then: python3 isoslo_crossover.py"
