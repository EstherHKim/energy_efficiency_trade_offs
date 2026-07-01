#!/usr/bin/env bash
# =====================================================================
# E7 (ICSE 2027): common OS-idle baseline — NO application deployed.
#
# Rationale: each load-sweep arm subtracts its own app-deployed idle, measured
# adjacent in time to its load runs (good drift control for dynamic_W). But the
# *absolute* idle differs across arms by ~0.56 W purely because the three idles
# were taken 5.5 h / 3.5 h apart and the machine cooled overnight (13.527 ->
# 13.383 -> 12.967 W, monotone with clock time). To anchor all arms to a common
# floor and reconcile with Experiment 1, measure OS idle with the app stopped.
#
# Run the polling/event idle measurements in this same session, back-to-back,
# to keep the common baseline temporally close to the per-arm idles.
#
# REQUIRES sudo (RAPL is root-only). You will be prompted once.
# Usage:  ./measure_os_idle.sh [REPS] [DURATION_S]
# =====================================================================
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RAPL="$HERE/../rapl_measure.py"
JBOSS_HOME="${JBOSS_HOME:-$HERE/../petstore_legacy/wildfly}"
REPS="${1:-5}"
DURATION="${2:-300}"
OUT="$HERE/results_os_idle"

[ -f "$RAPL" ] || { echo "rapl_measure.py not found: $RAPL"; exit 1; }

# Refuse to run if the app is up (we want OS idle, not app idle).
if ss -ltn 2>/dev/null | grep -q ':8080 '; then
   echo "!! something is listening on :8080 — stop the app first (jboss-cli :shutdown)."
   exit 1
fi

echo "Acquiring sudo for RAPL ..."; sudo -v
# keep sudo warm for the whole run
( while true; do sudo -n true; sleep 50; done ) & KA=$!
trap 'kill "$KA" 2>/dev/null; sudo pkill -f rapl_measure.py 2>/dev/null || true' EXIT

mkdir -p "$OUT"
for R in $(seq 1 "$REPS"); do
   RD="$OUT/run$R"; mkdir -p "$RD"
   echo "  os-idle run $R/$REPS: ${DURATION}s, no app"
   WIN_START=$(date +%s%3N)
   sudo python3 "$RAPL" > "$RD/energy.jsonl" 2>/dev/null &
   sleep "$DURATION"
   sudo pkill -f rapl_measure.py 2>/dev/null || true; sleep 1
   cat > "$RD/meta.json" <<EOF
{"context":"os-idle","setting":"os_idle","run":$R,"users":0,
 "app_deployed":false,
 "window_start_ms":$WIN_START,"warmup_s":0,"duration_s":$DURATION,"idle":true,
 "timestamp":"$(date -Iseconds)"}
EOF
done

echo "==> OS-idle baseline in $OUT"
echo "    Common baseline (W):"
python3 - "$OUT" <<'PY'
import sys, glob, statistics as s
sys.path.insert(0, "$HERE")
from summarize_slo import run_power
ws = [run_power(f)[0] for f in sorted(glob.glob(sys.argv[1] + "/run*/energy.jsonl"))]
print(f"      os_idle pkg = {s.mean(ws):.3f} +/- {s.stdev(ws) if len(ws)>1 else 0:.3f} W (n={len(ws)})")
print("    Use as: summarize_slo.py <arm> --baseline-w <this value>  to recompute dynamic_W")
PY
