#!/usr/bin/env bash
# ─────────────────────────────────────────────────────────────────────────────
# MEASUREMENT-ONLY SLO sweep against an ALREADY-RUNNING, warm server.
#
# Server lifecycle is handled SEPARATELY (start it once in another terminal and
# leave it up), so a single warm JVM is measured across every freshness-SLO
# setting — no per-setting restart, hence no cold-start / JIT-warmup energy bias.
#
#   Terminal A (start once, keep running):
#       ./run_polling.sh
#   Terminal B (measure):
#       ./measure_slo_sweep.sh petstore-polling
#
# polling: the poll interval (= freshness SLO) is changed at RUNTIME via
#          POST /rest/admin/poll-interval?ms=<L> — no restart between settings.
# event:   there is no poll timer; the two durability floors are separate server
#          starts (PETSTORE_JMS_PERSISTENT true/false). Start each, then run this
#          with SETTING=<persistent|nonpersistent> to label the output.
#
# Output: results_slo_<variant>/<setting>/run<n>/  (energy.jsonl, latency.json,
#         stats_*.json, locust_stats.csv, meta.json) — energy.jsonl is the
#         measurement window ONLY (warm, under load); analyse whole file (skip=0).
# ─────────────────────────────────────────────────────────────────────────────
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
CTX="${1:?usage: ./measure_slo_sweep.sh <petstore-polling|petstore-event>}"
VARIANT="${CTX#petstore-}"

# ── Config (override via env) ────────────────────────────────────────────────
USERS="${USERS:-100}"            # FIXED offered load (u100 = 10 orders/s)
SPAWN_RATE="${SPAWN_RATE:-100}"
PREWARM="${PREWARM:-180}"        # one-time under-load warmup BEFORE first measurement
WARMUP="${WARMUP:-30}"           # per-run re-stabilisation under load (JVM already hot)
DURATION="${DURATION:-300}"      # s of steady-state measurement per run
REPS="${REPS:-10}"
COOLDOWN="${COOLDOWN:-5}"
STABILIZE="${STABILIZE:-10}"     # s to settle after a runtime interval change

SLO_LEVELS="${SLO_LEVELS:-1000 500 200 100 50 20}"   # polling only (ms)
SETTING_OVERRIDE="${SETTING:-}"  # event: output label (persistent|nonpersistent)

REMOTE="${REMOTE:-basement200}"
RLOCUST="${RLOCUST:-\$HOME/petstore_loadgen/venv/bin/locust}"
RLOCUSTFILE="${RLOCUSTFILE:-\$HOME/petstore_loadgen/locustfile_orders.py}"
SUT_IP="${SUT_IP:-172.25.11.227}"
LOCAL_BASE="http://localhost:8080/${CTX}/rest"
RAPL="$HERE/../rapl_measure.py"
OUTROOT="$HERE/results_slo_${VARIANT}"

# ── Preflight ────────────────────────────────────────────────────────────────
[ -f "$RAPL" ] || { echo "rapl_measure.py not found: $RAPL"; exit 1; }
curl -sf "$LOCAL_BASE/orders/stats" >/dev/null 2>&1 \
   || { echo "Server not reachable at $LOCAL_BASE — start it first:"; \
        echo "   ./run_${VARIANT}.sh   (in another terminal, leave running)"; exit 1; }
ssh -o BatchMode=yes -o ConnectTimeout=8 "$REMOTE" true 2>/dev/null \
   || { echo "cannot ssh to load generator '$REMOTE'"; exit 1; }

echo "==> RAPL needs sudo. Authenticating once..."
sudo -v || { echo "sudo required for RAPL"; exit 1; }
( while true; do sleep 60; sudo -n true 2>/dev/null || exit; done ) & SUDO_KA=$!
cleanup() { kill "$SUDO_KA" 2>/dev/null; sudo pkill -f rapl_measure.py 2>/dev/null; }
trap cleanup EXIT
trap 'echo; echo "==> interrupted"; exit 130' INT TERM

# ── Helpers ──────────────────────────────────────────────────────────────────
remote_load() {  # $1 = seconds, $2 = logfile  (runs in foreground)
   ssh -o BatchMode=yes "$REMOTE" \
      "$RLOCUST -f $RLOCUSTFILE --host http://${SUT_IP}:8080/${CTX}/rest \
         --headless -u ${USERS} -r ${SPAWN_RATE} -t ${1}s \
         --only-summary --csv /tmp/slo_${VARIANT}" >"$2" 2>&1
}

set_interval() {  # $1 = ms  (polling only)
   curl -s -X POST "$LOCAL_BASE/admin/poll-interval?ms=$1" >/dev/null 2>&1
   local got; got=$(curl -s "$LOCAL_BASE/admin/poll-interval" 2>/dev/null)
   echo "    poll interval -> $got"
}

measure_run() {  # $1 = output dir
   local OUT="$1"; mkdir -p "$OUT"
   curl -s "$LOCAL_BASE/orders/stats" > "$OUT/stats_before.json" 2>/dev/null

   local TOTAL=$((WARMUP + DURATION))
   ( remote_load "$TOTAL" "$OUT/locust.log" ) & local LOAD_PID=$!

   sleep "$WARMUP"                                   # re-stabilise under load
   local WIN_START; WIN_START=$(date +%s%3N)         # SUT clock == server clock
   sudo python3 "$RAPL" > "$OUT/energy.jsonl" 2>/dev/null &
   sleep "$DURATION"
   sudo pkill -f rapl_measure.py 2>/dev/null; sleep 1
   wait "$LOAD_PID" 2>/dev/null

   curl -s "$LOCAL_BASE/orders/latency?since=${WIN_START}" > "$OUT/latency.json" 2>/dev/null
   curl -s "$LOCAL_BASE/orders/stats"                      > "$OUT/stats_after.json" 2>/dev/null
   scp -q "$REMOTE:/tmp/slo_${VARIANT}_stats.csv" "$OUT/locust_stats.csv" 2>/dev/null || true

   cat > "$OUT/meta.json" <<EOF
{"context":"$CTX","setting":"$SETTING","run":$R,"users":$USERS,
 "poll_interval_ms":"${CUR_INTERVAL:-NA}","jms_setting":"${SETTING_OVERRIDE:-NA}",
 "window_start_ms":$WIN_START,"warmup_s":$WARMUP,"duration_s":$DURATION,"prewarm_s":$PREWARM,
 "remote":"$REMOTE","sut_ip":"$SUT_IP","timestamp":"$(date -Iseconds)"}
EOF
   echo "      latency: $(cat "$OUT/latency.json")"
}

run_setting() {  # $1 = setting label
   SETTING="$1"
   echo ""; echo "==> === setting: $SETTING ==="
   for R in $(seq 1 "$REPS"); do
      echo "    [run $R/$REPS]"
      measure_run "$OUTROOT/$SETTING/run$R"
      sleep "$COOLDOWN"
   done
}

# ── One-time under-load warm-up (single warm JVM for the whole sweep) ─────────
echo "==> Measurement sweep: $CTX | fixed load u${USERS} | ${REPS} reps x ${DURATION}s"
echo "==> Output: $OUTROOT"
echo "==> Prewarm ${PREWARM}s under load (one-time, warms JIT before measuring)..."
remote_load "$PREWARM" "/tmp/slo_${VARIANT}_prewarm.log"

# ── Sweep ────────────────────────────────────────────────────────────────────
if [ "$VARIANT" = "polling" ]; then
   for L in $SLO_LEVELS; do
      CUR_INTERVAL="$L"
      set_interval "$L"
      sleep "$STABILIZE"
      run_setting "slo${L}"
   done
else
   CUR_INTERVAL="NA"
   run_setting "${SETTING_OVERRIDE:-event}"
fi

echo ""; echo "==> Sweep complete: $OUTROOT"
echo "    Analyse:  python3 summarize_slo.py $OUTROOT   (skip=0, whole window)"
