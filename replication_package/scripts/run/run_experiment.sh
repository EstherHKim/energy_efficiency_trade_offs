#!/usr/bin/env bash
# Automated polling-vs-event energy experiment.
#
# For ONE already-running version (start it first with ./run_polling.sh or
# ./run_event.sh in another window), this sweeps the workload levels
# 0, 10, 100, 1000 users, repeating each REPS times, and records RAPL energy +
# Locust throughput into a separate results folder per (level, run).
#
#   ./run_experiment.sh petstore-polling
#   ./run_experiment.sh petstore-event
#
# Results: results_experiment/<context>/u<users>/run<n>/
#            energy.jsonl        RAPL log (1 Hz, includes WARMUP — skip in analysis)
#            locust_stats.csv …  Locust throughput/latency (load runs only)
#            stats_before/after.json   order counts (useful-work = fulfilled delta)
#            meta.json           run metadata (level, run, durations, knobs, ts)
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
CTX="${1:?usage: ./run_experiment.sh <petstore-polling|petstore-event>}"

# ── Config (override via env) ────────────────────────────────────────────────
HOST="${HOST:-localhost:8080}"
WARMUP="${WARMUP:-30}"            # seconds, logged but discarded in analysis
DURATION="${DURATION:-300}"      # seconds of steady-state measurement per run
REPS="${REPS:-5}"                # repetitions per workload level
USER_LEVELS="${USER_LEVELS:-0 10 100}"
SPAWN_RATE="${SPAWN_RATE:-100}"  # locust ramp-up users/sec
COOLDOWN="${COOLDOWN:-10}"       # seconds between runs

BASE_URL="http://${HOST}/${CTX}/rest"
LOCUST="$HERE/../venv/bin/locust"
LOCUSTFILE="$HERE/../petstore_test/locustfile_orders.py"
RAPL="$HERE/../rapl_measure.py"
OUTROOT="$HERE/results_experiment_${CTX#petstore-}"   # petstore-polling -> results_experiment_polling

# ── Preflight ────────────────────────────────────────────────────────────────
[ -x "$LOCUST" ]    || { echo "locust not found at $LOCUST (create venv: see parent README)"; exit 1; }
[ -f "$LOCUSTFILE" ]|| { echo "locustfile not found: $LOCUSTFILE"; exit 1; }
[ -f "$RAPL" ]      || { echo "rapl_measure.py not found: $RAPL"; exit 1; }
if ! curl -sf "$BASE_URL/orders/stats" >/dev/null 2>&1; then
   echo "Server not reachable at $BASE_URL"
   echo "Start it first:  ./run_${CTX#petstore-}.sh   (in another window)"
   exit 1
fi

# RAPL needs root — authenticate once and keep the sudo timestamp alive.
echo "==> RAPL needs sudo. Authenticating once..."
sudo -v || { echo "sudo required for RAPL"; exit 1; }
( while true; do sleep 60; sudo -n true 2>/dev/null || exit; done ) &
SUDO_KA=$!
cleanup() { kill "$SUDO_KA" 2>/dev/null; sudo pkill -f rapl_measure.py 2>/dev/null; }
trap cleanup EXIT
# On Ctrl+C / TERM: clean up AND exit (previously it only cleaned up and kept looping).
trap 'echo; echo "==> interrupted — stopping experiment"; cleanup; exit 130' INT TERM

echo "==> Experiment: $CTX | levels: [$USER_LEVELS] x $REPS reps | warmup ${WARMUP}s + measure ${DURATION}s"
echo "==> Output: $OUTROOT"
TOTAL_MIN=$(( $(wc -w <<<"$USER_LEVELS") * REPS * (WARMUP + DURATION + COOLDOWN) / 60 ))
echo "==> Rough wall-clock: ~${TOTAL_MIN} min"

for U in $USER_LEVELS; do
   for R in $(seq 1 "$REPS"); do
      OUT="$OUTROOT/u${U}/run${R}"
      mkdir -p "$OUT"
      echo ""
      echo "==> [u=$U run=$R/$REPS] -> $OUT"

      # order counts before
      curl -s "$BASE_URL/orders/stats" > "$OUT/stats_before.json" 2>/dev/null

      # start energy monitoring (1 Hz JSONL)
      sudo python3 "$RAPL" > "$OUT/energy.jsonl" 2>/dev/null &
      sleep 0.5
      RAPL_PY=$(pgrep -f rapl_measure.py | head -1 || true)

      echo "    warmup ${WARMUP}s (discarded in analysis)..."
      sleep "$WARMUP"

      if [ "$U" -gt 0 ]; then
         echo "    load: $U users @1req/s for ${DURATION}s..."
         "$LOCUST" -f "$LOCUSTFILE" --host "$BASE_URL" --headless \
            -u "$U" -r "$SPAWN_RATE" -t "${DURATION}s" \
            --csv "$OUT/locust" --only-summary >"$OUT/locust.log" 2>&1
      else
         echo "    idle (u0): server running, no requests, ${DURATION}s..."
         sleep "$DURATION"
      fi

      # stop energy monitoring
      sudo pkill -f rapl_measure.py 2>/dev/null
      [ -n "${RAPL_PY:-}" ] && sudo kill -9 "$RAPL_PY" 2>/dev/null
      sleep 1

      # order counts after + metadata
      curl -s "$BASE_URL/orders/stats" > "$OUT/stats_after.json" 2>/dev/null
      cat > "$OUT/meta.json" <<EOF
{"context":"$CTX","users":$U,"run":$R,"warmup_s":$WARMUP,"duration_s":$DURATION,
 "work_iterations":"${PETSTORE_WORK_ITERATIONS:-unset}",
 "poll_interval_ms":"${PETSTORE_POLL_INTERVAL_MS:-NA}",
 "host":"$HOST","timestamp":"$(date -Iseconds)"}
EOF
      echo "    done. (cooldown ${COOLDOWN}s)"
      sleep "$COOLDOWN"
   done
done

echo ""
echo "==> Experiment complete. Results under: $OUTROOT"
echo "    Analyse energy:  python3 ../rapl_stats.py <run>/energy.jsonl --skip $WARMUP"
