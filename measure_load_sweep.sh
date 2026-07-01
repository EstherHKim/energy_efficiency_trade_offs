#!/usr/bin/env bash
# ─────────────────────────────────────────────────────────────────────────────
# MEASUREMENT-ONLY load sweep against an ALREADY-RUNNING, warm server.
#
# Experiment 3 (load sweep), two-terminal variant. The server lifecycle is handled
# SEPARATELY (start it once in another terminal and leave it up) so a single warm
# JVM is measured across every load — no per-setting restart, no cold-start bias.
# Unlike the SLO sweep there is NO server-side knob to change between settings: the
# offered load is varied purely on the CLIENT (Locust -u), so this script just
# sweeps USERS against the running server.
#
#   Terminal A (start once, keep running):
#       PETSTORE_POLL_INTERVAL_MS=1000 ./run_polling.sh      # polling campaign
#     or
#       PETSTORE_JMS_PERSISTENT=true   ./run_event.sh        # event campaign
#
#   Terminal B (measure):
#       ./measure_load_sweep.sh petstore-polling
#     or
#       ./measure_load_sweep.sh petstore-event
#
# Output: results_load_<variant>/u<N>/run<n>/  (energy.jsonl, latency.json,
#         stats_*.json, locust_stats.csv, meta.json) — energy.jsonl is the
#         measurement window ONLY (warm, under load); analyse the whole file:
#         python3 summarize_slo.py results_load_polling results_load_event
# ─────────────────────────────────────────────────────────────────────────────
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
CTX="${1:?usage: ./measure_load_sweep.sh <petstore-polling|petstore-event>}"
VARIANT="${CTX#petstore-}"

# ── Config (override via env) ────────────────────────────────────────────────
# Independent variable: offered load (Locust users; rate ≈ users/10 orders/s).
LOAD_LEVELS="${LOAD_LEVELS:-10 25 50 100 200 400}"   # = 1,2.5,5,10,20,40 orders/s
SPAWN_RATE="${SPAWN_RATE:-100}"

PREWARM="${PREWARM:-180}"        # one-time under-load warmup BEFORE the first measurement
WARMUP="${WARMUP:-30}"           # per-run re-stabilisation under THIS load (JVM already hot)
DURATION="${DURATION:-300}"      # s of steady-state measurement per run
REPS="${REPS:-5}"                # current stage: 5 reps per cell
COOLDOWN="${COOLDOWN:-5}"
STABILIZE="${STABILIZE:-10}"     # s to settle after the load changes
# Server-idle baseline (app deployed, NO load) into <outroot>/idle/. Needed so
# summarize_slo.py can compute dynamic_W / mJ_per_order; measure it per variant
# (polling idles WITH its poll timer running, event idles without one).
MEASURE_IDLE="${MEASURE_IDLE:-1}"

REMOTE="${REMOTE:-basement200}"
RLOCUST="${RLOCUST:-\$HOME/petstore_loadgen/venv/bin/locust}"
RLOCUSTFILE="${RLOCUSTFILE:-\$HOME/petstore_loadgen/locustfile_orders.py}"
SUT_IP="${SUT_IP:-172.25.11.227}"
LOCAL_BASE="http://localhost:8080/${CTX}/rest"
RAPL="$HERE/../rapl_measure.py"
OUTROOT="${OUTROOT:-$HERE/results_load_${VARIANT}}"

# Prewarm at the heaviest load so the JIT compiles the fulfilment path under the
# most stressful conditions before any measurement window opens.
PREWARM_USERS="${PREWARM_USERS:-$(echo $LOAD_LEVELS | tr ' ' '\n' | sort -n | tail -1)}"

# ── Preflight ────────────────────────────────────────────────────────────────
[ -f "$RAPL" ] || { echo "rapl_measure.py not found: $RAPL"; exit 1; }
curl -sf "$LOCAL_BASE/orders/stats" >/dev/null 2>&1 \
   || { echo "Server not reachable at $LOCAL_BASE — start it first in another terminal:"; \
        echo "   ./run_${VARIANT}.sh   (leave running)"; exit 1; }
ssh -o BatchMode=yes -o ConnectTimeout=8 "$REMOTE" true 2>/dev/null \
   || { echo "cannot ssh to load generator '$REMOTE'"; exit 1; }

# Record the server's ACTUAL held-constant config (lives in the server terminal,
# not here) by querying it directly, so meta.json has real provenance not "NA".
SERVER_POLL="$(curl -s "$LOCAL_BASE/admin/poll-interval" 2>/dev/null \
   | grep -o '"poll_interval_ms"[: ]*[0-9]\+' | grep -o '[0-9]\+' | head -1)"
SERVER_POLL="${SERVER_POLL:-NA}"   # event variant has no poll timer -> NA is correct
echo "==> Server reports poll_interval_ms=$SERVER_POLL"

echo "==> RAPL needs sudo. Authenticating once..."
sudo -v || { echo "sudo required for RAPL"; exit 1; }
( while true; do sleep 60; sudo -n true 2>/dev/null || exit; done ) & SUDO_KA=$!
cleanup() { kill "$SUDO_KA" 2>/dev/null; sudo pkill -f rapl_measure.py 2>/dev/null; }
trap cleanup EXIT
trap 'echo; echo "==> interrupted"; exit 130' INT TERM

# ── Helpers ──────────────────────────────────────────────────────────────────
remote_load() {  # $1 = users, $2 = seconds, $3 = logfile  (foreground)
   ssh -o BatchMode=yes "$REMOTE" \
      "$RLOCUST -f $RLOCUSTFILE --host http://${SUT_IP}:8080/${CTX}/rest \
         --headless -u ${1} -r ${SPAWN_RATE} -t ${2}s \
         --only-summary --csv /tmp/load_${VARIANT}" >"$3" 2>&1
}

measure_run() {  # $1 = output dir
   local OUT="$1"; mkdir -p "$OUT"
   # Reset accumulated orders so EVERY run starts from an empty table. Keeps the live
   # set (and DB scan cost) bounded and identical across runs -> no cross-run state
   # accumulation, no heap/GC drift. Catalog + seed customer are preserved server-side.
   curl -s -X DELETE "$LOCAL_BASE/orders/reset" > "$OUT/reset.json" 2>/dev/null
   curl -s "$LOCAL_BASE/orders/stats" > "$OUT/stats_before.json" 2>/dev/null

   # Server-idle baseline: app deployed, NO load (no warm-up needed).
   if [ "${IDLE_RUN:-0}" = "1" ]; then
      echo "      idle baseline: ${DURATION}s, no load"
      local WIN_START; WIN_START=$(date +%s%3N)
      sudo python3 "$RAPL" > "$OUT/energy.jsonl" 2>/dev/null &
      sleep "$DURATION"
      sudo pkill -f rapl_measure.py 2>/dev/null; sleep 1
      curl -s "$LOCAL_BASE/orders/stats" > "$OUT/stats_after.json" 2>/dev/null
      cat > "$OUT/meta.json" <<EOF
{"context":"$CTX","setting":"$SETTING","run":$R,"users":0,
 "poll_interval_ms":"$SERVER_POLL","jms_persistent":"${PETSTORE_JMS_PERSISTENT:-NA}",
 "window_start_ms":$WIN_START,"warmup_s":0,"duration_s":$DURATION,"prewarm_s":$PREWARM,"idle":true,
 "remote":"none","sut_ip":"$SUT_IP","timestamp":"$(date -Iseconds)"}
EOF
      return
   fi

   local TOTAL=$((WARMUP + DURATION))
   echo "      load: ${USERS}u for ${TOTAL}s (warmup ${WARMUP}s + measure ${DURATION}s) from ${REMOTE} -> ${SUT_IP}"
   ( remote_load "$USERS" "$TOTAL" "$OUT/locust.log" ) & local LOAD_PID=$!

   sleep "$WARMUP"                                   # re-stabilise under THIS load
   local WIN_START; WIN_START=$(date +%s%3N)         # SUT clock == server clock
   sudo python3 "$RAPL" > "$OUT/energy.jsonl" 2>/dev/null &
   sleep "$DURATION"
   sudo pkill -f rapl_measure.py 2>/dev/null; sleep 1
   wait "$LOAD_PID" 2>/dev/null

   curl -s "$LOCAL_BASE/orders/latency?since=${WIN_START}" > "$OUT/latency.json" 2>/dev/null
   curl -s "$LOCAL_BASE/orders/stats"                      > "$OUT/stats_after.json" 2>/dev/null
   scp -q "$REMOTE:/tmp/load_${VARIANT}_stats.csv" "$OUT/locust_stats.csv" 2>/dev/null || true

   cat > "$OUT/meta.json" <<EOF
{"context":"$CTX","setting":"$SETTING","run":$R,"users":$USERS,
 "poll_interval_ms":"$SERVER_POLL","jms_persistent":"${PETSTORE_JMS_PERSISTENT:-NA}",
 "window_start_ms":$WIN_START,"warmup_s":$WARMUP,"duration_s":$DURATION,"prewarm_s":$PREWARM,
 "remote":"$REMOTE","sut_ip":"$SUT_IP","timestamp":"$(date -Iseconds)"}
EOF
   echo "      latency: $(cat "$OUT/latency.json")"
}

run_setting() {  # $1 = setting label, USERS already exported
   SETTING="$1"
   echo ""; echo "==> === load: ${SETTING} (u${USERS}) ==="
   for R in $(seq 1 "$REPS"); do
      echo "    [run $R/$REPS]"
      measure_run "$OUTROOT/$SETTING/run$R"
      sleep "$COOLDOWN"
   done
}

# ── One-time under-load warm-up (single warm JVM for the whole sweep) ─────────
echo "==> Load measurement sweep: $CTX | loads [$LOAD_LEVELS] u | ${REPS} reps x ${DURATION}s"
echo "==> Output: $OUTROOT"
echo "==> Prewarm ${PREWARM}s under u${PREWARM_USERS} (one-time, warms JIT before measuring)..."
remote_load "$PREWARM_USERS" "$PREWARM" "/tmp/load_${VARIANT}_prewarm.log"

# ── Sweep ────────────────────────────────────────────────────────────────────
# Server-idle baseline first (app deployed, no load) -> $OUTROOT/idle/.
if [ "$MEASURE_IDLE" = "1" ]; then
   USERS=0; IDLE_RUN=1; run_setting "idle"; IDLE_RUN=0
fi

for U in $LOAD_LEVELS; do
   export USERS="$U"
   sleep "$STABILIZE"
   run_setting "u${U}"
done

echo ""; echo "==> Sweep complete: $OUTROOT"
echo "    Analyse:  python3 summarize_slo.py $OUTROOT   (skip=0, whole window)"
