#!/usr/bin/env bash
# =====================================================================
#  E1 (ICSE 2027): iso-SLO 2D grid  =  offered load  x  freshness SLO.
#
#  The headline "fair" comparison. Experiment 3 found polling cheaper at u400,
#  but only because its p95 latency was allowed to grow to ~1 s. This grid holds
#  the FRESHNESS SLO constant at each load: for polling the poll interval is set
#  equal to the SLO target; the event variant is freshness-independent. We then
#  read off, per load, the energy of each architecture at a matched p95, and
#  locate the iso-SLO crossover load (if any).
#
#  It is a thin wrapper over the validated run_slo_sweep.sh (which already takes
#  USERS + OUTROOT via env), looped over LOADS. One OUTROOT per (load, variant):
#      results_isoslo_u<N>_polling/   slo<L>/ + idle/
#      results_isoslo_u<N>_event/     persistent/ nonpersistent/ + idle/
#
#  REQUIRES sudo (RAPL) + reachable remote loadgen (basement200). run_slo_sweep.sh
#  prompts for sudo once per call; this wrapper pre-warms sudo and keeps it alive.
#
#  RUNTIME (defaults below): per load  =  (|SLO_LEVELS| poll sweeps + 2 event)
#  x REPS x (WARMUP+DURATION). With 4 SLO levels, REPS=5, 60+180 s => ~3 h/load,
#  ~12 h for 4 loads. Trim SLO_LEVELS / LOADS / DURATION / REPS to fit the slot.
#
#  Usage:
#    ./run_isoslo_grid.sh                       # defaults
#    LOADS="100 200 400" SLO_LEVELS="100 50 20" REPS=5 DURATION=180 \
#       ./run_isoslo_grid.sh
# =====================================================================
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SWEEP="$HERE/run_slo_sweep.sh"

# Loads worth the iso-SLO comparison: skip u10 (far below any crossover), focus
# on the mid/high band where Exp3 saw the fixed-interval crossover.
LOADS="${LOADS:-50 100 200 400}"
# Tight SLOs that bracket the event p95 (6-21 ms) so polling is forced to match
# real freshness; add 1000/500 only if you also want the loose end for a curve.
export SLO_LEVELS="${SLO_LEVELS:-200 100 50 20}"
export EVENT_VARIANTS="${EVENT_VARIANTS:-persistent nonpersistent}"
export REPS="${REPS:-5}"
export WARMUP="${WARMUP:-60}"
export DURATION="${DURATION:-180}"
export MEASURE_IDLE="${MEASURE_IDLE:-1}"

[ -x "$SWEEP" ] || { echo "run_slo_sweep.sh not found/executable: $SWEEP"; exit 1; }

echo "Acquiring sudo for RAPL ..."; sudo -v || { echo "sudo required"; exit 1; }
( while true; do sudo -n true; sleep 50; done ) & KA=$!
trap 'kill "$KA" 2>/dev/null || true' EXIT

echo "==> iso-SLO grid: loads=[$LOADS] x SLO=[$SLO_LEVELS]  reps=$REPS dur=${DURATION}s"
START=$(date +%s)
for N in $LOADS; do
   for CTX in petstore-polling petstore-event; do
      V="${CTX#petstore-}"
      OUT="$HERE/results_isoslo_u${N}_${V}"
      echo; echo "──> load u$N | $CTX  ->  $OUT"
      USERS="$N" OUTROOT="$OUT" "$SWEEP" "$CTX" \
         || { echo "!! sweep failed: u$N $CTX (continuing)"; }
   done
done
echo; echo "==> iso-SLO grid done in $(( ($(date +%s)-START)/60 )) min"
echo "    Analyse each: python3 summarize_slo.py results_isoslo_u<N>_polling results_isoslo_u<N>_event"
echo "    Then: python3 isoslo_crossover.py   (matches polling interval to event p95 per load)"
