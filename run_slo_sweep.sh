#!/usr/bin/env bash
# ─────────────────────────────────────────────────────────────────────────────
# SLO-anchored energy sweep: "equal freshness" polling-vs-event comparison.
#
# Idea (see paper notes): instead of sweeping load at a FIXED poll interval — which
# structurally favours polling — we hold the OFFERED LOAD fixed and the FRESHNESS
# SLO as the independent variable, tying the polling interval to the SLO. Event is
# SLO-independent (it fulfils immediately) so it appears as a flat baseline.
#
#   polling:  for each SLO L, restart with PETSTORE_POLL_INTERVAL_MS = L, measure.
#   event:    one run per durability variant (persistent / nonpersistent) baseline.
#
# Freshness is VERIFIED server-side via GET /orders/latency?since=<window_start_ms>
# (added to PurchaseOrderEndpoint) — no extra client load on the SUT.
#
# Load is generated REMOTELY from the client machine (basement200) so client CPU
# power does not pollute the SUT's RAPL reading.
#
#   ./run_slo_sweep.sh petstore-polling
#   ./run_slo_sweep.sh petstore-event
#
# Output: results_slo_<ctx>/<setting>/run<n>/
#           energy.jsonl   RAPL log (1 Hz) — measurement window ONLY (warmup runs
#                          under load BEFORE this starts, so JIT is already warm;
#                          analyse the whole file, no warmup to skip)
#           latency.json   placed->fulfilled distribution for THIS window (SLO check)
#           stats_after.json  pending/fulfilled counts (useful-work)
#           locust_stats.csv  achieved throughput / accept latency (pulled from client)
#           meta.json      setting, run, window_start_ms, knobs, timestamps
# ─────────────────────────────────────────────────────────────────────────────
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
CTX="${1:?usage: ./run_slo_sweep.sh <petstore-polling|petstore-event>}"
VARIANT="${CTX#petstore-}"   # polling | event

# ── Config (override via env) ────────────────────────────────────────────────
JBOSS_HOME="${JBOSS_HOME:-$HERE/../petstore_legacy/wildfly}"
JAVA8="${PETSTORE_JAVA8_HOME:-$HOME/.sdkman/candidates/java/8.0.432-tem}"

USERS="${USERS:-100}"            # FIXED offered load (u100 = 10 orders/s)
SPAWN_RATE="${SPAWN_RATE:-100}"
WARMUP="${WARMUP:-60}"           # s of UNDER-LOAD warmup before measuring (JIT warm-up)
DURATION="${DURATION:-300}"      # s of steady-state measurement per run
REPS="${REPS:-5}"
COOLDOWN="${COOLDOWN:-10}"
# Also measure a server-idle baseline (app deployed, NO load) into <outroot>/idle/.
# summarize_slo.py auto-detects an 'idle' setting as the floor for dynamic energy.
# Cleanest on the EVENT variant (no polling timer => pure server floor).
MEASURE_IDLE="${MEASURE_IDLE:-0}"

# Independent variable.
#   polling: freshness SLO targets (ms) -> poll interval is set equal to each.
#   event:   durability variants (PETSTORE_JMS_PERSISTENT true/false).
SLO_LEVELS="${SLO_LEVELS:-1000 500 200 100 50 20}"
EVENT_VARIANTS="${EVENT_VARIANTS:-persistent nonpersistent}"

# Remote load generator (client machine) + the SUT address it must hit.
REMOTE="${REMOTE:-basement200}"
RLOCUST="${RLOCUST:-\$HOME/petstore_loadgen/venv/bin/locust}"
RLOCUSTFILE="${RLOCUSTFILE:-\$HOME/petstore_loadgen/locustfile_orders.py}"
SUT_IP="${SUT_IP:-172.25.11.227}"     # SUT IP reachable FROM the client machine
LOCAL_BASE="http://localhost:8080/${CTX}/rest"   # readiness/latency probes (on SUT)

RAPL="$HERE/../rapl_measure.py"
# OUTROOT defaults to results_slo_<variant> (u100 campaign). Override per load to
# avoid clobbering, e.g. OUTROOT=.../results_slo_polling_u10 USERS=10 ...
OUTROOT="${OUTROOT:-$HERE/results_slo_${VARIANT}}"

# ── Preflight ────────────────────────────────────────────────────────────────
[ -x "$JAVA8/bin/java" ] || { echo "Java 8 not found at $JAVA8 (set PETSTORE_JAVA8_HOME)"; exit 1; }
[ -f "$RAPL" ]           || { echo "rapl_measure.py not found: $RAPL"; exit 1; }
[ -x "$JBOSS_HOME/bin/jboss-cli.sh" ] || { echo "jboss-cli not found under $JBOSS_HOME"; exit 1; }
ssh -o BatchMode=yes -o ConnectTimeout=8 "$REMOTE" true 2>/dev/null \
   || { echo "cannot ssh to load generator '$REMOTE' (non-interactive)"; exit 1; }

echo "==> RAPL needs sudo. Authenticating once..."
sudo -v || { echo "sudo required for RAPL"; exit 1; }
( while true; do sleep 60; sudo -n true 2>/dev/null || exit; done ) & SUDO_KA=$!

SERVER_PID=""
cleanup() {
   kill "$SUDO_KA" 2>/dev/null
   sudo pkill -f rapl_measure.py 2>/dev/null
   stop_server
}
trap cleanup EXIT
trap 'echo; echo "==> interrupted"; exit 130' INT TERM

# ── Server lifecycle (reuse the validated run_<variant>.sh, then clean shutdown) ─
wait_ready() {  # poll the REST stats endpoint until the app answers (or timeout)
   local t=0
   until curl -sf "$LOCAL_BASE/orders/stats" >/dev/null 2>&1; do
      sleep 2; t=$((t+2))
      [ "$t" -ge 180 ] && { echo "    !! server not ready after ${t}s"; return 1; }
   done
   echo "    server ready after ~${t}s"
}

start_server() {  # extra env knobs are exported by the caller before invoking
   echo "    starting $CTX ..."
   ( exec "$HERE/run_${VARIANT}.sh" >"$RUN_LOG" 2>&1 ) & SERVER_PID=$!
   wait_ready
}

stop_server() {
   [ -z "${SERVER_PID:-}" ] && return 0
   "$JBOSS_HOME/bin/jboss-cli.sh" --connect command=:shutdown >/dev/null 2>&1
   # wait for port 8080 to free
   local t=0
   while ss -ltn 2>/dev/null | grep -q ':8080 '; do
      sleep 2; t=$((t+2))
      [ "$t" -ge 60 ] && { sudo pkill -f 'jboss.*standalone' 2>/dev/null; break; }
   done
   wait "$SERVER_PID" 2>/dev/null
   SERVER_PID=""
}

# ── One measured run: load runs for WARMUP+DURATION; RAPL measures only the final
#    DURATION, so the JVM is JIT-warmed UNDER LOAD before measurement begins. ────
measure_run() {  # $1 = output dir
   local OUT="$1"; mkdir -p "$OUT"

   # ── Server-idle baseline: app deployed, NO load (no warm-up needed). Captures
   #    the shared platform+server floor used for software-induced subtraction. ──
   if [ "${IDLE_RUN:-0}" = "1" ]; then
      echo "      idle baseline: ${DURATION}s, no load"
      curl -s "$LOCAL_BASE/orders/stats" > "$OUT/stats_before.json" 2>/dev/null
      local WIN_START; WIN_START=$(date +%s%3N)
      sudo python3 "$RAPL" > "$OUT/energy.jsonl" 2>/dev/null &
      sleep "$DURATION"
      sudo pkill -f rapl_measure.py 2>/dev/null; sleep 1
      curl -s "$LOCAL_BASE/orders/stats" > "$OUT/stats_after.json" 2>/dev/null
      cat > "$OUT/meta.json" <<EOF
{"context":"$CTX","setting":"$SETTING","run":$R,"users":0,
 "poll_interval_ms":"${PETSTORE_POLL_INTERVAL_MS:-NA}",
 "jms_persistent":"${PETSTORE_JMS_PERSISTENT:-NA}",
 "work_iterations":"${PETSTORE_WORK_ITERATIONS:-unset}",
 "window_start_ms":$WIN_START,"warmup_s":0,"duration_s":$DURATION,"idle":true,
 "remote":"none","sut_ip":"$SUT_IP","timestamp":"$(date -Iseconds)"}
EOF
      return
   fi

   curl -s "$LOCAL_BASE/orders/stats" > "$OUT/stats_before.json" 2>/dev/null

   # Start the remote load for the FULL warmup+measure span, in the background.
   local TOTAL=$((WARMUP + DURATION))
   echo "      load: ${USERS}u for ${TOTAL}s (warmup ${WARMUP}s + measure ${DURATION}s) from ${REMOTE} -> ${SUT_IP}"
   ssh -o BatchMode=yes "$REMOTE" \
      "$RLOCUST -f $RLOCUSTFILE --host http://${SUT_IP}:8080/${CTX}/rest \
         --headless -u ${USERS} -r ${SPAWN_RATE} -t ${TOTAL}s \
         --only-summary --csv /tmp/slo_${VARIANT}" >"$OUT/locust.log" 2>&1 &
   local LOAD_PID=$!

   # Warm up UNDER LOAD: exercises the fulfilment path so HotSpot JIT-compiles it
   # before we measure (otherwise run1 of every setting is cold and biased high).
   sleep "$WARMUP"

   # Now open the energy window on the already-warm system; load keeps running.
   local WIN_START; WIN_START=$(date +%s%3N)   # SUT clock == server clock
   sudo python3 "$RAPL" > "$OUT/energy.jsonl" 2>/dev/null &
   sleep "$DURATION"
   sudo pkill -f rapl_measure.py 2>/dev/null; sleep 1

   wait "$LOAD_PID" 2>/dev/null   # let the remote load finish cleanly

   # verify freshness for THIS window + record useful work
   curl -s "$LOCAL_BASE/orders/latency?since=${WIN_START}" > "$OUT/latency.json" 2>/dev/null
   curl -s "$LOCAL_BASE/orders/stats"                      > "$OUT/stats_after.json" 2>/dev/null
   scp -q "$REMOTE:/tmp/slo_${VARIANT}_stats.csv" "$OUT/locust_stats.csv" 2>/dev/null || true

   cat > "$OUT/meta.json" <<EOF
{"context":"$CTX","setting":"$SETTING","run":$R,"users":$USERS,
 "poll_interval_ms":"${PETSTORE_POLL_INTERVAL_MS:-NA}",
 "jms_persistent":"${PETSTORE_JMS_PERSISTENT:-NA}",
 "work_iterations":"${PETSTORE_WORK_ITERATIONS:-unset}",
 "window_start_ms":$WIN_START,"warmup_s":$WARMUP,"duration_s":$DURATION,
 "remote":"$REMOTE","sut_ip":"$SUT_IP","timestamp":"$(date -Iseconds)"}
EOF
   echo "      latency: $(cat "$OUT/latency.json")"
}

# ── Sweep ────────────────────────────────────────────────────────────────────
echo "==> SLO sweep: $CTX | fixed load u${USERS} | ${REPS} reps x ${DURATION}s"
echo "==> Output: $OUTROOT"
export JAVA_HOME="$JAVA8" JAVA="$JAVA8/bin/java"

run_setting() {  # $1 = setting label (subdir)
   SETTING="$1"
   echo ""
   echo "==> === setting: $SETTING ==="
   RUN_LOG="$OUTROOT/$SETTING/server.log"; mkdir -p "$OUTROOT/$SETTING"
   start_server || { echo "    skipping $SETTING (server failed)"; stop_server; return; }
   for R in $(seq 1 "$REPS"); do
      echo "    [run $R/$REPS]"
      measure_run "$OUTROOT/$SETTING/run$R"
      sleep "$COOLDOWN"
   done
   stop_server
}

# Optional server-idle baseline (app deployed, no load) -> $OUTROOT/idle/.
if [ "$MEASURE_IDLE" = "1" ]; then
   IDLE_RUN=1; run_setting "idle"; IDLE_RUN=0
fi

if [ "$VARIANT" = "polling" ]; then
   for L in $SLO_LEVELS; do
      export PETSTORE_POLL_INTERVAL_MS="$L"   # poll interval = freshness SLO
      run_setting "slo${L}"
   done
else
   for V in $EVENT_VARIANTS; do
      case "$V" in
         persistent)    export PETSTORE_JMS_PERSISTENT=true  ;;
         nonpersistent) export PETSTORE_JMS_PERSISTENT=false ;;
      esac
      run_setting "$V"
   done
fi

echo ""
echo "==> Sweep complete: $OUTROOT"
echo "    Analyse:  python3 summarize_slo.py $OUTROOT"
