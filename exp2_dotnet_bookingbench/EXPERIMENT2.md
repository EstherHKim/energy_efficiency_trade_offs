# BookingBench Experiment 2: Energy at Equal Freshness

SLO-anchored energy sweep for polling vs event-driven architectures.

## Overview

Holds offered load **fixed** and sweeps freshness SLO as the independent variable:
- **Polling**: Poll interval set equal to each SLO target (1000, 500, 200, 100, 50, 20ms)
- **Event**: Baseline at fixed ~8ms p95, two durability modes (persistent / non-persistent)

Mirrors JPetStore Experiment 2 protocol but on the BookingBench .NET/SQL Server stack.

## Running

### Single SLO sweep (one load level)

```bash
# Polling arm: sweeps across SLO levels
USERS=100 ./run_slo_sweep.sh polling

# Event arm: persistent + non-persistent baselines
USERS=100 ./run_slo_sweep.sh event
```

Results → `results_slo_polling/` and `results_slo_event/`

**Config (override via env):**
- `USERS` — offered load (100 = ~10 bookings/s, equivalent to JPetStore u100)
- `SLO_LEVELS` — freshness targets in ms (default: 1000 500 200 100 50 20)
- `EVENT_VARIANTS` — durability modes (default: persistent nonpersistent)
- `REPS` — repetitions per setting (default: 5, warm runs)
- `WARMUP` — pre-measurement under-load JIT warmup in seconds (default: 60)
- `DURATION` — steady-state measurement window in seconds (default: 300)
- `MEASURE_IDLE` — include idle baseline (default: 1)

### Full iso-SLO 2D grid (load × freshness)

```bash
# Default loads: 50, 100, 200, 400 users
./run_isoslo_grid.sh

# Or custom loads:
LOADS="50 100" SLO_LEVELS="1000 500 200 100" REPS=5 ./run_isoslo_grid.sh
```

Runtime: ~3h per load × number of SLO levels. With defaults (~6h total).

Results per load:
```
results_isoslo_u50_polling/   slo1000/ slo500/ ... persistent/ nonpersistent/ idle/
results_isoslo_u50_event/
results_isoslo_u100_polling/
results_isoslo_u100_event/
...
```

## Analysis

### Summarize per variant

```bash
# Single load
python3 summarize_slo.py results_slo_polling results_slo_event

# All iso-SLO results
for N in 50 100 200 400; do
  python3 summarize_slo.py results_isoslo_u${N}_polling results_isoslo_u${N}_event
done
```

Produces → `summary_slo.csv` per variant directory.

Metrics per row (setting):
- `pkg_mean_W`, `pkg_stdev_W` — package power (mean ± std)
- `dynamic_W` — power above idle baseline
- `mJ_per_booking` — energy per fulfilled booking
- `p95_ms` — achieved freshness (median across runs)
- `n_runs`, `n_kept` — total and outlier-filtered repetitions (GSMP IQR rule)

### Locate crossover

```bash
# After running all iso-SLO sweeps and summarizing
python3 isoslo_crossover.py [--loads 50 100 200 400]
```

Finds: per load, which architecture is cheaper at equal freshness.

Output table:
```
load | event p95 | event mJ/booking | poll@SLO | poll p95 | poll mJ/booking | winner
  50 |       8ms |            100.5 |  slo200  |  195ms  |             95.2 | polling
 100 |       8ms |            100.2 |  slo100  |   98ms  |            105.0 | event
 ...
```

## Key Differences from JPetStore

1. **Stack**: .NET 10 / EF Core / SQL Server (Edora's stack) vs. Java / SQLite
2. **Durability**: Event variant can compare persistent vs. non-persistent journal writes
3. **Load model**: Direct booking/s rate instead of Locust concurrent users
4. **Client**: Remote bb_client binary (same isolation as JPetStore)

## Files

- `run_slo_sweep.sh` — Single SLO sweep (fixed load, variable freshness SLO)
- `run_isoslo_grid.sh` — Wrapper: 2D grid across loads and SLOs
- `summarize_slo.py` — GSMP-conformant analysis: aggregate RAPL + latency
- `isoslo_crossover.py` — Crossover analysis: energy winner per load

## Requirements

- Remote loadgen on `basement200` with `bb_client` binary
- SQL Server container `bb-sql` running on port 1433
- `sudo` + NOPASSWD `rapl_measure.py` (same as Exp1)
- Petstore ref: `rapl_measure.py` at `/home/hki/Edora_staticbase/`

## Notes

- **Idle baseline**: Recorded automatically if `MEASURE_IDLE=1` (default).
  Use for dynamic energy subtraction in `summarize_slo.py`.
- **Warm JVM**: One API instance per SLO setting (polling) or variant (event).
  Order table cleared before each run to prevent GC/plan drift.
- **Latency**: p95 placed→fulfilled, verified from remote client (not client-side load).
