#!/usr/bin/env bash
# ─────────────────────────────────────────────────────────────────────────────
# LOAD sweep: "does the polling-vs-event crossover hold at different load?"
#
# Experiment 3 (see paper). Experiments 1 and 2 both FIX the offered load at u100
# (10 orders/s); this sweep makes the OFFERED LOAD the independent variable and
# holds everything else constant, so it generalises the single-load result.
#
# Hypothesis:
#   polling power is ~flat in load  (a fixed DB scan per tick, interval fixed),
#   event   power rises ~linearly   (a per-message cost paid per order),
#   => the two power curves cross at some load N*: below N* the event cost is
#      smaller (polling pays a load-independent scan overhead), above N* polling
#      is cheaper (event pays per message). The crossover moves toward
#      polling-favourable as load increases.
#
#   polling:  one warm JVM at a FIXED poll interval (default 1000 ms, = Exp1),
#             swept across loads.
#   event:    one warm JVM (default PERSISTENT delivery), swept across the same
#             loads. Run a second campaign with PETSTORE_JMS_PERSISTENT=false for
#             the non-persistent baseline if desired.
#
# A SINGLE warm JVM is reused across every load (nothing needs a restart when only
# the client load changes), matching the "single warm JVM swept across settings"
# methodology of Experiment 2 — no per-setting cold-start / JIT bias.
#
# Load is generated REMOTELY from the client machine so its CPU power does not
# pollute the SUT's RAPL reading. Freshness is verified server-side per window.
#
#   ./run_load_sweep.sh petstore-polling
#   ./run_load_sweep.sh petstore-event
#
# Output: results_load_<variant>/u<N>/run<n>/   (same per-run layout as the SLO
#         sweep) — analyse with the existing summariser, which already reads the
#         per-run 'users' from meta.json:
#         python3 summarize_slo.py results_load_polling results_load_event
# ─────────────────────────────────────────────────────────────────────────────
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
CTX="${1:?usage: ./run_load_sweep.sh <petstore-polling|petstore-event>}"
VARIANT="${CTX#petstore-}"   # polling | event

# ── Config (override via env) ────────────────────────────────────────────────
JBOSS_HOME="${JBOSS_HOME:-$HERE/../petstore_legacy/wildfly}"
JAVA8="${PETSTORE_JAVA8_HOME:-$HOME/.sdkman/candidates/java/8.0.432-tem}"

# Independent variable: offered load (Locust users; rate ≈ users/10 orders/s).
LOAD_LEVELS="${LOAD_LEVELS:-10 25 50 100 200 400}"   # = 1,2.5,5,10,20,40 orders/s
SPAWN_RATE="${SPAWN_RATE:-100}"

# Held constant across the sweep.
export PETSTORE_POLL_INTERVAL_MS="${PETSTORE_POLL_INTERVAL_MS:-1000}"  # polling: fixed (= Exp1)
export PETSTORE_JMS_PERSISTENT="${PETSTORE_JMS_PERSISTENT:-true}"      # event: PERSISTENT by default
export PETSTORE_WORK_ITERATIONS="${PETSTORE_WORK_ITERATIONS:-50000}"  # equal work per order

PREWARM="${PREWARM:-180}"        # one-time under-load warmup BEFORE the first measurement
WARMUP="${WARMUP:-60}"           # per-run re-stabilisation under that load before measuring
DURATION="${DURATION:-300}"      # s of steady-state measurement per run
REPS="${REPS:-5}"                # current stage: 5 reps per cell
COOLDOWN="${COOLDOWN:-10}"
# Optional server-idle baseline (app deployed, NO load) into <outroot>/idle/.
# summarize_slo.py auto-detects 'idle' as the dynamic-energy floor.
MEASURE_IDLE="${MEASURE_IDLE:-0}"

# Remote load generator + the SUT address it must hit.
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
wait_ready() {
   local t=0
   until curl -sf "$LOCAL_BASE/orders/stats" >/dev/null 2>&1; do
      sleep 2; t=$((t+2))
      [ "$t" -ge 180 ] && { echo "    !! server not ready after ${t}s"; return 1; }
   done
   echo "    server ready after ~${t}s"
}

start_server() {
   echo "    starting $CTX  (poll=${PETSTORE_POLL_INTERVAL_MS}ms, persistent=${PETSTORE_JMS_PERSISTENT}, work=${PETSTORE_WORK_ITERATIONS}) ..."
   ( exec "$HERE/run_${VARIANT}.sh" >"$RUN_LOG" 2>&1 ) & SERVER_PID=$!
   wait_ready
}

stop_server() {
   [ -z "${SERVER_PID:-}" ] && return 0
   "$JBOSS_HOME/bin/jboss-cli.sh" --connect command=:shutdown >/dev/null 2>&1
   local t=0
   while ss -ltn 2>/dev/null | grep -q ':8080 '; do
      sleep 2; t=$((t+2))
      [ "$t" -ge 60 ] && { sudo pkill -f 'jboss.*standalone' 2>/dev/null; break; }
   done
   wait "$SERVER_PID" 2>/dev/null
   SERVER_PID=""
}

# ── Remote load helper ───────────────────────────────────────────────────────
remote_load() {  # $1 = users, $2 = seconds, $3 = logfile  (foreground)
   ssh -o BatchMode=yes "$REMOTE" \
      "$RLOCUST -f $RLOCUSTFILE --host http://${SUT_IP}:8080/${CTX}/rest \
         --headless -u ${1} -r ${SPAWN_RATE} -t ${2}s \
         --only-summary --csv /tmp/load_${VARIANT}" >"$3" 2>&1
}

# ── One measured run: load runs for WARMUP+DURATION; RAPL measures only the final
#    DURATION, so the JVM is already warm under THIS load before measurement. ────
measure_run() {  # $1 = output dir
   local OUT="$1"; mkdir -p "$OUT"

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

   local TOTAL=$((WARMUP + DURATION))
   echo "      load: ${USERS}u for ${TOTAL}s (warmup ${WARMUP}s + measure ${DURATION}s) from ${REMOTE} -> ${SUT_IP}"
   ( remote_load "$USERS" "$TOTAL" "$OUT/locust.log" ) & local LOAD_PID=$!

   sleep "$WARMUP"                                    # warm/stabilise under THIS load
   local WIN_START; WIN_START=$(date +%s%3N)          # SUT clock == server clock
   sudo python3 "$RAPL" > "$OUT/energy.jsonl" 2>/dev/null &
   sleep "$DURATION"
   sudo pkill -f rapl_measure.py 2>/dev/null; sleep 1

   wait "$LOAD_PID" 2>/dev/null

   curl -s "$LOCAL_BASE/orders/latency?since=${WIN_START}" > "$OUT/latency.json" 2>/dev/null
   curl -s "$LOCAL_BASE/orders/stats"                      > "$OUT/stats_after.json" 2>/dev/null
   scp -q "$REMOTE:/tmp/load_${VARIANT}_stats.csv" "$OUT/locust_stats.csv" 2>/dev/null || true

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

run_setting() {  # $1 = setting label (subdir), USERS already exported
   SETTING="$1"
   echo ""; echo "==> === load: ${SETTING} (u${USERS}) ==="
   for R in $(seq 1 "$REPS"); do
      echo "    [run $R/$REPS]"
      measure_run "$OUTROOT/$SETTING/run$R"
      sleep "$COOLDOWN"
   done
}

# ── Sweep ────────────────────────────────────────────────────────────────────
echo "==> Load sweep: $CTX | poll=${PETSTORE_POLL_INTERVAL_MS}ms persistent=${PETSTORE_JMS_PERSISTENT}"
echo "==> loads: [$LOAD_LEVELS] u | ${REPS} reps x ${DURATION}s | output: $OUTROOT"
export JAVA_HOME="$JAVA8" JAVA="$JAVA8/bin/java"

# Single warm JVM for the whole sweep: start once, prewarm under the heaviest load.
RUN_LOG="$OUTROOT/server.log"; mkdir -p "$OUTROOT"
start_server || { echo "    server failed to start"; stop_server; exit 1; }

echo "==> Prewarm ${PREWARM}s under u${PREWARM_USERS} (one-time, warms JIT before measuring)..."
remote_load "$PREWARM_USERS" "$PREWARM" "/tmp/load_${VARIANT}_prewarm.log"

# Optional server-idle baseline (app deployed, no load).
if [ "$MEASURE_IDLE" = "1" ]; then
   USERS=0; IDLE_RUN=1; run_setting "idle"; IDLE_RUN=0
fi

for U in $LOAD_LEVELS; do
   export USERS="$U"
   run_setting "u${U}"
done

stop_server
echo ""; echo "==> Sweep complete: $OUTROOT"
echo "    Analyse:  python3 summarize_slo.py $OUTROOT"
