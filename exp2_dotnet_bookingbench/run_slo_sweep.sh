#!/usr/bin/env bash
# =============================================================================
# BookingBench (.NET / SQL Server) SLO-anchored energy sweep (Experiment 2).
#
# Equal freshness comparison: holds offered load fixed, sweeps freshness SLO.
#   polling:  for each SLO L, restart API with POLL_MS = L, measure.
#   event:    one run per durability variant (persistent / nonpersistent).
#
# Mirrors petstore/Petstore_event run_slo_sweep.sh:
#   * ONE warm API process per setting (restart for each polling SLO).
#   * Order table cleared via POST /api/admin/reset before every run.
#   * Load generated REMOTELY (basement200) so client CPU power excluded.
#   * RAPL logged 1 Hz over warmup+duration; analysis uses full window.
#   * SQL Server persistence (Edora's stack), in Docker.
#
# Usage:
#   ./run_slo_sweep.sh polling
#   ./run_slo_sweep.sh event
#
# Output: results_slo_<variant>/<setting>/run<n>/
#           energy.jsonl   latency.json  stats_after.json  meta.json
# =============================================================================
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
VARIANT="${1:?usage: ./run_slo_sweep.sh <polling|event>}"
case "$VARIANT" in polling) MODE=Polling;; event) MODE=Event;; *) echo "bad variant"; exit 1;; esac

# ── Config (override via env) ────────────────────────────────────────────────
USERS="${USERS:-100}"          # Fixed offered load (u100 = 10 bookings/s)
SPAWN_RATE="${SPAWN_RATE:-100}"
WARMUP="${WARMUP:-60}"         # s of under-load warmup before measuring (JIT warm-up)
DURATION="${DURATION:-300}"    # s of steady-state measurement per run
REPS="${REPS:-5}"
COOLDOWN="${COOLDOWN:-10}"
MEASURE_IDLE="${MEASURE_IDLE:-0}"

# Independent variable.
#   polling: freshness SLO targets (ms) -> poll interval is set equal to each.
#   event:   durability variants.
SLO_LEVELS="${SLO_LEVELS:-1000 500 200 100 50 20}"
EVENT_VARIANTS="${EVENT_VARIANTS:-persistent nonpersistent}"

# Remote load generator + SUT address.
REMOTE="${REMOTE:-hki@172.25.11.200}"
REMOTE_CLIENT="${REMOTE_CLIENT:-/home/hki/bb_client}"
SUT_IP="${SUT_IP:-172.25.11.227}"
REMOTE_BASE="http://${SUT_IP}:8080"
LOCAL_BASE="http://127.0.0.1:8080"

# SQL Server connection string.
CS="${CS:-Server=127.0.0.1,1433;Database=BookingBench;User Id=sa;Password=BookingBench!2026;TrustServerCertificate=True}"
PORT="${PORT:-8080}"
API_DLL="$ROOT/src/BookingBench.Api/bin/Release/net10.0/BookingBench.Api.dll"
RAPL="/usr/bin/python3 /home/hki/Edora_staticbase/rapl_measure.py"
OUTROOT="${OUTROOT:-$HERE/results_slo_${VARIANT}}"

export DOTNET_CLI_TELEMETRY_OPTOUT=1 DOTNET_NOLOGO=1 ASPNETCORE_ENVIRONMENT=Production

# ── Preflight ────────────────────────────────────────────────────────────────
[ -f "$API_DLL" ] || { echo "API not built: $API_DLL"; exit 1; }
ssh -o BatchMode=yes -o ConnectTimeout=8 "$REMOTE" "test -x $REMOTE_CLIENT" \
  || { echo "remote client not found/executable at $REMOTE:$REMOTE_CLIENT"; exit 1; }
( sudo -n $RAPL >/dev/null 2>&1 & p=$!; sleep 1; sudo -n /usr/bin/pkill -f rapl_measure.py 2>/dev/null; wait $p 2>/dev/null )
sudo -n /usr/bin/pkill -f rapl_measure.py 2>/dev/null || true

echo "==> RAPL needs sudo. Authenticating once..."
sudo -v || { echo "sudo required for RAPL"; exit 1; }
( while true; do sleep 60; sudo -n true 2>/dev/null || exit; done ) & SUDO_KA=$!

cleanup() {
  kill "$SUDO_KA" 2>/dev/null || true
  sudo -n /usr/bin/pkill -f rapl_measure.py 2>/dev/null || true
  fuser -k "${PORT}/tcp" 2>/dev/null || true
}
trap cleanup EXIT
trap 'echo; echo "==> interrupted"; cleanup; exit 130' INT TERM

# ── Start API and wait ready ─────────────────────────────────────────────────
start_api() {
  local poll_ms="${1:-5000}"
  fuser -k "${PORT}/tcp" 2>/dev/null || true; sleep 1
  echo "    starting API  mode=$MODE  poll=${poll_ms}ms"
  setsid dotnet "$API_DLL" --Booking:Mode="$MODE" --Booking:PollIntervalMs="$poll_ms" \
    --Database:Provider=SqlServer --ConnectionStrings:SqlServer="$CS" \
    --Booking:SeedResources=50 \
    --Kestrel:Endpoints:Http:Url="http://0.0.0.0:${PORT}" >/tmp/bb_slo_${VARIANT}.log 2>&1 </dev/null &
  up=0; for _ in $(seq 1 40); do sleep 1; curl -sf "$LOCAL_BASE/health" >/dev/null && { up=1; break; }; done
  [ "$up" = 1 ] || { echo "API failed to start"; tail -5 /tmp/bb_slo_${VARIANT}.log; return 1; }
  curl -s "$LOCAL_BASE/" | grep -q "\"mode\":\"$MODE\"" || { echo "mode mismatch"; return 1; }
  curl -s -X POST "$LOCAL_BASE/api/admin/reset" >/dev/null
  echo "    API up & reset. pre-warming under load (u100=10 bk/s)..."
  ssh -o BatchMode=yes "$REMOTE" "$REMOTE_CLIENT --base-url $REMOTE_BASE --rate 10 --warmup-s 0 --duration-s 60" \
    >/dev/null 2>&1 || echo "    (prewarm client returned nonzero — continuing)"
  curl -s -X POST "$LOCAL_BASE/api/admin/reset" >/dev/null
}

# ── One measured run ─────────────────────────────────────────────────────────
measure_run() {
  local OUT="$1"; mkdir -p "$OUT"

  # Idle baseline if requested.
  if [ "${IDLE_RUN:-0}" = "1" ]; then
    echo "      idle baseline: ${DURATION}s, no load"
    curl -s "$LOCAL_BASE/api/bookings/stats" > "$OUT/stats_before.json" 2>/dev/null
    local WIN_START; WIN_START=$(date +%s%3N)
    sudo -n $RAPL > "$OUT/energy.jsonl" 2>/dev/null &
    sleep "$DURATION"
    sudo -n /usr/bin/pkill -f rapl_measure.py 2>/dev/null; sleep 1
    curl -s "$LOCAL_BASE/api/bookings/stats" > "$OUT/stats_after.json" 2>/dev/null
    cat > "$OUT/meta.json" <<EOF
{"context":"bookingbench-$VARIANT","setting":"$SETTING","run":$R,"users":0,
 "poll_interval_ms":"${POLL_MS:-NA}",
 "window_start_ms":$WIN_START,"warmup_s":0,"duration_s":$DURATION,"idle":true,
 "remote":"none","sut_ip":"$SUT_IP","timestamp":"$(date -Iseconds)"}
EOF
    return
  fi

  curl -s "$LOCAL_BASE/api/bookings/stats" > "$OUT/stats_before.json" 2>/dev/null

  # Start remote load for warmup+measure span.
  local TOTAL=$((WARMUP + DURATION))
  local RATE=$((USERS / 10))  # USERS=100 -> rate=10 bookings/s (matches JPetStore u100)
  echo "      load: ${USERS}u (${RATE} bk/s) for ${TOTAL}s (warmup ${WARMUP}s + measure ${DURATION}s) from ${REMOTE} -> ${SUT_IP}"
  ssh -o BatchMode=yes "$REMOTE" \
    "$REMOTE_CLIENT --base-url $REMOTE_BASE --rate $RATE --warmup-s $WARMUP --duration-s $DURATION --out /tmp/bb_slo_lat_${VARIANT}.json" \
    >/dev/null 2>&1 & LOAD_PID=$!

  # Warm up UNDER LOAD: JIT-compile fulfillment path before measurement.
  sleep "$WARMUP"

  # Open energy window on warm system; load keeps running.
  local WIN_START; WIN_START=$(date +%s%3N)
  sudo -n $RAPL > "$OUT/energy.jsonl" 2>/dev/null &
  sleep "$DURATION"
  sudo -n /usr/bin/pkill -f rapl_measure.py 2>/dev/null; sleep 1

  wait "$LOAD_PID" 2>/dev/null   # let the remote load finish cleanly

  # Record useful work + freshness.
  curl -s "$LOCAL_BASE/api/bookings/stats?sinceUnixMs=$WIN_START" > "$OUT/stats_after.json" 2>/dev/null
  scp -q "$REMOTE:/tmp/bb_slo_lat_${VARIANT}.json" "$OUT/latency.json" 2>/dev/null || echo '{}' > "$OUT/latency.json"

  cat > "$OUT/meta.json" <<EOF
{"context":"bookingbench-$VARIANT","setting":"$SETTING","run":$R,"users":$USERS,
 "poll_interval_ms":"${POLL_MS:-NA}",
 "window_start_ms":$WIN_START,"warmup_s":$WARMUP,"duration_s":$DURATION,
 "remote":"$REMOTE","sut_ip":"$SUT_IP","timestamp":"$(date -Iseconds)"}
EOF
  echo "      latency: $(cat "$OUT/latency.json" | head -c 100)..."
}

# ── Sweep ────────────────────────────────────────────────────────────────────
echo "==> SLO sweep: bookingbench-$VARIANT | fixed load u${USERS} | ${REPS} reps x ${DURATION}s"
echo "==> Output: $OUTROOT"

run_setting() {
  SETTING="$1"
  local poll_ms="${2:-5000}"
  echo ""
  echo "==> === setting: $SETTING (poll=${poll_ms}ms) ==="
  mkdir -p "$OUTROOT/$SETTING"
  start_api "$poll_ms" || { echo "    skipping $SETTING (API failed)"; fuser -k "${PORT}/tcp" 2>/dev/null || true; return; }
  for R in $(seq 1 "$REPS"); do
    echo "    [run $R/$REPS]"
    measure_run "$OUTROOT/$SETTING/run$R"
    sleep "$COOLDOWN"
  done
  fuser -k "${PORT}/tcp" 2>/dev/null || true
}

# Optional idle baseline.
if [ "$MEASURE_IDLE" = "1" ]; then
  IDLE_RUN=1; run_setting "idle" 5000; IDLE_RUN=0
fi

if [ "$VARIANT" = "polling" ]; then
  for L in $SLO_LEVELS; do
    export POLL_MS="$L"
    run_setting "slo${L}" "$L"
  done
else
  for V in $EVENT_VARIANTS; do
    export POLL_MS="NA"
    run_setting "$V" 5000   # event doesn't poll; interval is dummy
  done
fi

echo ""
echo "==> SLO sweep complete: $OUTROOT"
echo "    Analyse:  python3 summarize_slo.py $OUTROOT"
