#!/usr/bin/env bash
# ─────────────────────────────────────────────────────────────────────────────
# Re-measure the EVENT idle baseline only (no load generator needed).
#
# Why: in results_burst_event the idle baseline was noisy (pkg_stdev ~0.74 W vs
# ~0.03 W for the polling idle and for the event LOAD runs). Because
#   dynamic_W = pkg_mean(load) - pkg_mean(idle)
# a wobbly idle injects that uncertainty straight into every event mJ/order. The
# rankings are safe (load-run sd is tiny) but the ABSOLUTE energy is not. This
# script collects a fresh, larger idle sample so the baseline is solid, WITHOUT
# touching the existing results_burst_event/idle (writes to a separate dir), then
# recomputes the event mJ/order with the new baseline next to the old one.
#
# Run against the ALREADY-RUNNING, warm event server (the same JVM you measured):
#       ./remeasure_event_idle.sh
# Override: DURATION=180 REPS=6 OUTDIR=... CTX=petstore-event ./remeasure_event_idle.sh
# ─────────────────────────────────────────────────────────────────────────────
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
CTX="${CTX:-petstore-event}"
VARIANT="${CTX#petstore-}"

DURATION="${DURATION:-180}"     # s per idle rep (idle is flat; reps cut variance)
REPS="${REPS:-6}"
COOLDOWN="${COOLDOWN:-5}"
OUTDIR="${OUTDIR:-$HERE/results_burst_${VARIANT}/idle2}"   # fresh dir, non-destructive
OLDIDLE="${OLDIDLE:-$HERE/results_burst_${VARIANT}/idle}"  # for comparison only
SUMMARY="${SUMMARY:-$HERE/results_burst_${VARIANT}/summary_burst.csv}"
RAPL="$HERE/../rapl_measure.py"
LOCAL_BASE="http://localhost:8080/${CTX}/rest"

# ── Preflight ────────────────────────────────────────────────────────────────
[ -f "$RAPL" ] || { echo "rapl_measure.py not found: $RAPL"; exit 1; }
curl -sf "$LOCAL_BASE/orders/stats" >/dev/null 2>&1 \
   || { echo "Server not reachable at $LOCAL_BASE — start it first: ./run_${VARIANT}.sh"; exit 1; }

# Same runtime marker the launcher writes, so meta records the real jms_persistent.
MARKER="$HERE/.server_runtime.json"
mk() { [ -f "$MARKER" ] && python3 -c "import json;print(json.load(open('$MARKER')).get('$1','NA'))" 2>/dev/null || echo NA; }
if [ "$(mk context)" = "$CTX" ]; then JMS_PERSIST="$(mk jms_persistent)"; else JMS_PERSIST="${PETSTORE_JMS_PERSISTENT:-NA}"; fi

echo "==> Re-measuring $CTX idle baseline: ${REPS} reps x ${DURATION}s (jms_persistent=$JMS_PERSIST)"
echo "==> Output: $OUTDIR  (existing $OLDIDLE left untouched)"
mkdir -p "$OUTDIR"

echo "==> RAPL needs sudo. Authenticating once..."
sudo -v || { echo "sudo required for RAPL"; exit 1; }
( while true; do sleep 60; sudo -n true 2>/dev/null || exit; done ) & SUDO_KA=$!
cleanup() { kill "$SUDO_KA" 2>/dev/null; sudo pkill -f rapl_measure.py 2>/dev/null; }
trap cleanup EXIT
trap 'echo; echo "==> interrupted"; exit 130' INT TERM

# ── Idle reps ────────────────────────────────────────────────────────────────
for R in $(seq 1 "$REPS"); do
   OUT="$OUTDIR/run$R"; mkdir -p "$OUT"
   echo "    [idle run $R/$REPS] ${DURATION}s, no load"
   curl -s -X DELETE "$LOCAL_BASE/orders/reset" > "$OUT/reset.json" 2>/dev/null
   curl -s "$LOCAL_BASE/orders/stats"           > "$OUT/stats_before.json" 2>/dev/null
   WIN_START=$(date +%s%3N)
   sudo python3 "$RAPL" > "$OUT/energy.jsonl" 2>/dev/null &
   sleep "$DURATION"
   sudo pkill -f rapl_measure.py 2>/dev/null; sleep 1
   curl -s "$LOCAL_BASE/orders/stats" > "$OUT/stats_after.json" 2>/dev/null
   cat > "$OUT/meta.json" <<EOF
{"context":"$CTX","setting":"idle","pattern":"idle","factor":0,"run":$R,
 "mean_rate":0,"pool_users":0,"poll_interval_ms":"NA","jms_persistent":"$JMS_PERSIST",
 "window_start_ms":$WIN_START,"warmup_s":0,"duration_s":$DURATION,"idle":true,
 "remote":"none","timestamp":"$(date -Iseconds)","note":"idle re-measure (baseline refresh)"}
EOF
   sleep "$COOLDOWN"
done

# ── Recompute event mJ/order with the NEW baseline vs the OLD one ─────────────
echo ""; echo "==> done -> $OUTDIR"
python3 - "$OUTDIR" "$OLDIDLE" "$SUMMARY" <<'PY'
import sys, csv, glob, statistics as st
from pathlib import Path
import make_summary as M   # reuse run_power() (skip_s=0: idle has no warmup phase)

def idle_pkgs(d):
    vals = []
    for ej in sorted(glob.glob(f"{d}/run*/energy.jsonl")):
        try: vals.append(M.run_power(Path(ej), skip_s=0)[0])
        except Exception: pass
    return vals

new, old = idle_pkgs(sys.argv[1]), idle_pkgs(sys.argv[2])
def desc(v): return (f"n={len(v)} mean={st.mean(v):.3f} sd={st.pstdev(v):.3f} "
                     f"median={st.median(v):.3f} min={min(v):.3f} max={max(v):.3f}") if v else "(none)"
print(f"\n    OLD idle: {desc(old)}")
print(f"    NEW idle: {desc(new)}")
if not new:
    print("    !! no new idle parsed — nothing to recompute"); sys.exit(0)

new_base = st.median(new)   # median = robust to a stray rep
old_base = st.mean(old) if old else None
print(f"\n    baseline used: NEW median={new_base:.3f} W   (OLD mean={old_base if old_base is None else round(old_base,3)})")

rows = list(csv.DictReader(open(sys.argv[3])))
print(f"\n    {'pattern':<8} {'pkg_W':>8} {'rps':>6} {'dyn_old':>8} {'dyn_new':>8} {'mJ_old':>7} {'mJ_new':>7} {'Δ%':>6}")
for r in rows:
    if r['setting'] == 'idle': continue
    pkg = float(r['pkg_mean_W']); rps = float(r['fulfilled_rps'])
    if rps <= 0: continue
    dyn_old = float(r['dynamic_W']); mj_old = float(r['mJ_per_order'])
    dyn_new = pkg - new_base; mj_new = dyn_new / rps * 1000
    dpct = (mj_new - mj_old) / mj_old * 100 if mj_old else 0.0
    print(f"    {r['setting']:<8} {pkg:>8.3f} {rps:>6.2f} {dyn_old:>8.3f} {dyn_new:>8.3f} "
          f"{mj_old:>7.1f} {mj_new:>7.1f} {dpct:>+6.1f}")
print("\n    (If NEW sd << OLD sd and Δ% are small, the burstiness conclusions are robust.)")
print("    To adopt the new baseline in the main summary, repoint summarize_burst.py")
print("    at the idle2 dir, or replace results_burst_event/idle with idle2 after review.")
PY
