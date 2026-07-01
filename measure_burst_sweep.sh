#!/usr/bin/env bash
# ─────────────────────────────────────────────────────────────────────────────
# MEASUREMENT-ONLY arrival-pattern (burstiness) sweep against an ALREADY-RUNNING,
# warm server. Experiment 3 (burstiness), two-terminal variant.
#
# Independent variable: the ARRIVAL PATTERN (steady / bursty / diurnal), at a
# FIXED mean rate and a FIXED poll interval. Only the temporal concentration of
# arrivals changes; mean throughput is matched across patterns (each pattern
# integrates to MEAN_RATE over a whole number of BURST_PERIODs, and the window is
# forced to an integer multiple of BURST_PERIOD). This isolates burstiness as the
# single cause, so polling-vs-event differences are attributable to *when* work
# arrives, not how much.
#
#   Terminal A (start once, keep running) — pick the SAME poll interval for polling
#   that Experiment 1/3 used so results are comparable:
#       PETSTORE_POLL_INTERVAL_MS=1000 ./run_polling.sh        # polling campaign
#     or
#       PETSTORE_JMS_PERSISTENT=true   ./run_event.sh          # event campaign
#
#   Terminal B (measure):
#       ./measure_burst_sweep.sh petstore-polling
#     or
#       ./measure_burst_sweep.sh petstore-event
#
# Output: results_burst_<variant>/<pattern>/run<n>/  (energy.jsonl, latency.json,
#         stats_*.json, locust_stats.csv, meta.json). Analyse with:
#         python3 summarize_burst.py results_burst_polling results_burst_event
# ─────────────────────────────────────────────────────────────────────────────
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
CTX="${1:?usage: ./measure_burst_sweep.sh <petstore-polling|petstore-event>}"
VARIANT="${CTX#petstore-}"

# ── Config (override via env) ────────────────────────────────────────────────
# Patterns to sweep, encoded "label:pattern:factor". For bursty, factor = peak/mean
# (duty = 1/factor, OFF rate 0). For diurnal, factor is ignored (amplitude is
# DIURNAL_AMP). steady uses factor 1.
SETTINGS="${SETTINGS:-steady:steady:1 burst4:bursty:4 burst10:bursty:10 diurnal:diurnal:1}"

MEAN_RATE="${MEAN_RATE:-10}"        # aggregate mean orders/s, HELD CONSTANT (= u100)
BURST_PERIOD="${BURST_PERIOD:-60}"  # pattern period (s); window must be a multiple
DIURNAL_AMP="${DIURNAL_AMP:-0.8}"   # sinusoid amplitude (<=1 keeps lambda>=0)
PEAK_FACTOR_MAX="${PEAK_FACTOR_MAX:-10}"   # size the user pool for the largest peak

PREWARM="${PREWARM:-180}"           # one-time under-load warmup BEFORE first measure
WARMUP="${WARMUP:-60}"              # per-run re-stabilisation (aligned to a period)
DURATION="${DURATION:-360}"         # s of measurement per run (MUST be k*BURST_PERIOD)
REPS="${REPS:-5}"
COOLDOWN="${COOLDOWN:-5}"
MEASURE_IDLE="${MEASURE_IDLE:-1}"

REMOTE="${REMOTE:-basement200}"
RLOCUST="${RLOCUST:-\$HOME/petstore_loadgen/venv/bin/locust}"
RLOCUSTFILE="${RLOCUSTFILE:-\$HOME/petstore_loadgen/locustfile_burst.py}"
SUT_IP="${SUT_IP:-172.25.11.227}"
LOCAL_BASE="http://localhost:8080/${CTX}/rest"
RAPL="$HERE/../rapl_measure.py"
OUTROOT="${OUTROOT:-$HERE/results_burst_${VARIANT}}"

# Fixed user pool, sized so per-user wait stays >= ~1 s at the largest peak.
POOL_USERS="${POOL_USERS:-$(python3 -c "import math;print(int(math.ceil($MEAN_RATE*$PEAK_FACTOR_MAX))+20)")}"

# Window must cover whole periods or the mean is biased toward the ON phase.
if [ $(( DURATION % ${BURST_PERIOD%.*} )) -ne 0 ]; then
   echo "ERROR: DURATION ($DURATION) must be an integer multiple of BURST_PERIOD ($BURST_PERIOD)."
   echo "       e.g. DURATION=360 with BURST_PERIOD=60 (6 periods)."
   exit 1
fi

# ── Preflight ────────────────────────────────────────────────────────────────
[ -f "$RAPL" ] || { echo "rapl_measure.py not found: $RAPL"; exit 1; }
[ -f "$HERE/locustfile_burst.py" ] || { echo "locustfile_burst.py not found next to this script"; exit 1; }
curl -sf "$LOCAL_BASE/orders/stats" >/dev/null 2>&1 \
   || { echo "Server not reachable at $LOCAL_BASE — start it first: ./run_${VARIANT}.sh"; exit 1; }
ssh -o BatchMode=yes -o ConnectTimeout=8 "$REMOTE" true 2>/dev/null \
   || { echo "cannot ssh to load generator '$REMOTE'"; exit 1; }

# Ship the burst locustfile to the generator so the remote run uses THIS version.
echo "==> Copying locustfile_burst.py to $REMOTE ..."
scp -q "$HERE/locustfile_burst.py" "$REMOTE:\$HOME/petstore_loadgen/locustfile_burst.py" \
   || scp -q "$HERE/locustfile_burst.py" "$REMOTE:petstore_loadgen/locustfile_burst.py" \
   || { echo "failed to scp locustfile_burst.py to $REMOTE"; exit 1; }

SERVER_POLL="$(curl -s "$LOCAL_BASE/admin/poll-interval" 2>/dev/null \
   | grep -o '"poll_interval_ms"[: ]*[0-9]\+' | grep -o '[0-9]\+' | head -1)"
SERVER_POLL="${SERVER_POLL:-NA}"

# The server's real launch knobs (e.g. jms_persistent) live in Terminal A's shell,
# not here, so read them from the marker run_{event,polling}.sh wrote at startup.
# Validate the marker's context matches the arm we're measuring; if it's stale,
# don't trust it — fall back to this shell's env (which is usually unset -> NA).
MARKER="$HERE/.server_runtime.json"
mk() { [ -f "$MARKER" ] && python3 -c "import json;print(json.load(open('$MARKER')).get('$1','NA'))" 2>/dev/null || echo NA; }
MARKER_CTX="$(mk context)"
if [ "$MARKER_CTX" = "$CTX" ]; then
   JMS_PERSIST="$(mk jms_persistent)"
   [ "$SERVER_POLL" = "NA" ] && SERVER_POLL="$(mk poll_interval_ms)"
else
   JMS_PERSIST="${PETSTORE_JMS_PERSISTENT:-NA}"
   [ -f "$MARKER" ] && echo "WARNING: runtime marker context='$MARKER_CTX' != '$CTX' (stale marker?); jms_persistent falls back to env='$JMS_PERSIST'"
fi
echo "==> Server: poll_interval_ms=$SERVER_POLL | jms_persistent=$JMS_PERSIST | mean_rate=${MEAN_RATE}/s | pool=${POOL_USERS}u"

echo "==> RAPL needs sudo. Authenticating once..."
sudo -v || { echo "sudo required for RAPL"; exit 1; }
( while true; do sleep 60; sudo -n true 2>/dev/null || exit; done ) & SUDO_KA=$!
cleanup() { kill "$SUDO_KA" 2>/dev/null; sudo pkill -f rapl_measure.py 2>/dev/null; }
trap cleanup EXIT
trap 'echo; echo "==> interrupted"; exit 130' INT TERM

# ── Helpers ──────────────────────────────────────────────────────────────────
remote_load() {  # $1 pattern  $2 factor  $3 seconds  $4 logfile  (foreground)
   ssh -o BatchMode=yes "$REMOTE" \
      "BURST_PATTERN=$1 MEAN_RATE=$MEAN_RATE BURST_FACTOR=$2 \
       BURST_PERIOD=$BURST_PERIOD DIURNAL_AMP=$DIURNAL_AMP \
       $RLOCUST -f $RLOCUSTFILE --host http://${SUT_IP}:8080/${CTX}/rest \
         --headless -u ${POOL_USERS} -r ${POOL_USERS} -t ${3}s \
         --only-summary --csv /tmp/load_${VARIANT}" >"$4" 2>&1
}

measure_run() {  # $1 = output dir
   local OUT="$1"; mkdir -p "$OUT"
   curl -s -X DELETE "$LOCAL_BASE/orders/reset" > "$OUT/reset.json" 2>/dev/null
   curl -s "$LOCAL_BASE/orders/stats" > "$OUT/stats_before.json" 2>/dev/null

   if [ "${IDLE_RUN:-0}" = "1" ]; then
      echo "      idle baseline: ${DURATION}s, no load"
      local WIN_START; WIN_START=$(date +%s%3N)
      sudo python3 "$RAPL" > "$OUT/energy.jsonl" 2>/dev/null &
      sleep "$DURATION"
      sudo pkill -f rapl_measure.py 2>/dev/null; sleep 1
      curl -s "$LOCAL_BASE/orders/stats" > "$OUT/stats_after.json" 2>/dev/null
      cat > "$OUT/meta.json" <<EOF
{"context":"$CTX","setting":"idle","pattern":"idle","factor":0,"run":$R,
 "mean_rate":0,"burst_period_s":$BURST_PERIOD,"pool_users":0,
 "poll_interval_ms":"$SERVER_POLL","jms_persistent":"$JMS_PERSIST",
 "window_start_ms":$WIN_START,"warmup_s":0,"duration_s":$DURATION,"prewarm_s":$PREWARM,"idle":true,
 "remote":"none","sut_ip":"$SUT_IP","timestamp":"$(date -Iseconds)"}
EOF
      return
   fi

   local TOTAL=$((WARMUP + DURATION))
   echo "      pattern=${PATTERN} factor=${FACTOR}: ${POOL_USERS}u pool for ${TOTAL}s (warmup ${WARMUP}s + measure ${DURATION}s)"
   ( remote_load "$PATTERN" "$FACTOR" "$TOTAL" "$OUT/locust.log" ) & local LOAD_PID=$!

   sleep "$WARMUP"
   local WIN_START; WIN_START=$(date +%s%3N)
   sudo python3 "$RAPL" > "$OUT/energy.jsonl" 2>/dev/null &
   sleep "$DURATION"
   sudo pkill -f rapl_measure.py 2>/dev/null; sleep 1
   wait "$LOAD_PID" 2>/dev/null

   curl -s "$LOCAL_BASE/orders/latency?since=${WIN_START}" > "$OUT/latency.json" 2>/dev/null
   curl -s "$LOCAL_BASE/orders/stats"                      > "$OUT/stats_after.json" 2>/dev/null
   scp -q "$REMOTE:/tmp/load_${VARIANT}_stats.csv" "$OUT/locust_stats.csv" 2>/dev/null || true

   cat > "$OUT/meta.json" <<EOF
{"context":"$CTX","setting":"$SETTING","pattern":"$PATTERN","factor":$FACTOR,"run":$R,
 "mean_rate":$MEAN_RATE,"burst_period_s":$BURST_PERIOD,"diurnal_amp":$DIURNAL_AMP,"pool_users":$POOL_USERS,
 "poll_interval_ms":"$SERVER_POLL","jms_persistent":"$JMS_PERSIST",
 "window_start_ms":$WIN_START,"warmup_s":$WARMUP,"duration_s":$DURATION,"prewarm_s":$PREWARM,
 "remote":"$REMOTE","sut_ip":"$SUT_IP","timestamp":"$(date -Iseconds)"}
EOF
   echo "      latency: $(cat "$OUT/latency.json")"
}

run_setting() {  # $1 = "label:pattern:factor"
   SETTING="${1%%:*}"; local rest="${1#*:}"; PATTERN="${rest%%:*}"; FACTOR="${rest##*:}"
   echo ""; echo "==> === pattern: ${SETTING} (${PATTERN}, factor ${FACTOR}) ==="
   for R in $(seq 1 "$REPS"); do
      echo "    [run $R/$REPS]"
      measure_run "$OUTROOT/$SETTING/run$R"
      sleep "$COOLDOWN"
   done
}

# ── One-time under-load warm-up at the steady mean (single warm JVM) ──────────
echo "==> Burstiness sweep: $CTX | settings [$SETTINGS] | mean ${MEAN_RATE}/s | ${REPS} reps x ${DURATION}s"
echo "==> Output: $OUTROOT"
echo "==> Prewarm ${PREWARM}s at steady mean (one-time, warms JIT)..."
remote_load "steady" "1" "$PREWARM" "/tmp/load_${VARIANT}_prewarm.log"

# ── Sweep ────────────────────────────────────────────────────────────────────
if [ "$MEASURE_IDLE" = "1" ]; then
   IDLE_RUN=1; PATTERN=idle; FACTOR=0; run_setting "idle:idle:0"; IDLE_RUN=0
fi
for S in $SETTINGS; do
   run_setting "$S"
done

echo ""; echo "==> done -> $OUTROOT"
echo "==> analyse: python3 summarize_burst.py $OUTROOT"
