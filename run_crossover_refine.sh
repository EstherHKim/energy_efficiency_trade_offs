#!/usr/bin/env bash
# =====================================================================
#  E2 (ICSE 2027): tighten the load crossover from Experiment 3.
#
#  Exp3 saw the per-order energy crossover between u200 (event wins) and u400
#  (polling wins) — a large unsampled gap. This fills it with u250/u300/u350 for
#  all three arms so the crossover load N* can be reported with a CI (fit
#  dynamic_W(load) per arm and solve for the intersection).
#
#  Writes to SEPARATE *_refine OUTROOTs so the verified Exp3 dataset is untouched;
#  analysis merges the two (see merge_crossover.py / extend analyze_stats LOADS).
#  Each arm measures its OWN idle adjacent in time (drift control, per E7). To
#  reduce time-of-day confounding (E4) prefer running this in one sitting and,
#  if redoing from scratch, interleave arms run-by-run rather than arm-by-arm.
#
#  REQUIRES sudo (RAPL) + remote loadgen (basement200).
#  RUNTIME: 3 loads x 5 reps x (60+300 s) x 3 arms ~= 2.25 h (+ idles).
#
#  Usage:  ./run_crossover_refine.sh
#          LOAD_LEVELS="250 300 350" REPS=5 DURATION=300 ./run_crossover_refine.sh
# =====================================================================
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SWEEP="$HERE/run_load_sweep.sh"

export LOAD_LEVELS="${LOAD_LEVELS:-250 300 350}"
export REPS="${REPS:-5}"
export DURATION="${DURATION:-300}"
export MEASURE_IDLE="${MEASURE_IDLE:-1}"

[ -x "$SWEEP" ] || { echo "run_load_sweep.sh not found/executable: $SWEEP"; exit 1; }

echo "Acquiring sudo for RAPL ..."; sudo -v || { echo "sudo required"; exit 1; }
( while true; do sudo -n true; sleep 50; done ) & KA=$!
trap 'kill "$KA" 2>/dev/null || true' EXIT

# (arm label | CTX | env overrides) — same knobs the original Exp3 campaign used.
run_arm() {  # $1=outroot suffix  $2=CTX  $3..=env assignments
   local suffix="$1" ctx="$2"; shift 2
   local out="$HERE/results_load_${suffix}_refine"
   echo; echo "──> $suffix  ($ctx)  ->  $out   [$*]"
   env "$@" USERS=0 OUTROOT="$out" "$SWEEP" "$ctx" \
      || echo "!! $suffix sweep failed (continuing)"
}

echo "==> crossover refine: loads=[$LOAD_LEVELS]  reps=$REPS dur=${DURATION}s"
START=$(date +%s)
run_arm polling             petstore-polling PETSTORE_POLL_INTERVAL_MS=1000
run_arm event_persistent    petstore-event   PETSTORE_JMS_PERSISTENT=true
run_arm event_nonpersistent petstore-event   PETSTORE_JMS_PERSISTENT=false
echo; echo "==> refine done in $(( ($(date +%s)-START)/60 )) min"
echo "    Summaries: python3 summarize_slo.py results_load_{polling,event_persistent,event_nonpersistent}_refine"
echo "    Then extend analyze_stats.py LOADS with 250 300 350 (point ARMS at *_refine) and re-run,"
echo "    or fit dynamic_W(load) across the merged 9 levels to solve for N* with a CI."
