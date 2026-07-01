# Replication Package — Polling vs. Event-Driven Energy/Freshness Trade-offs

Anonymous replication data for **Experiment 1** (idle and sustained load at a
fixed polling interval) and **Experiment 2** (energy at equal freshness / SLO
crossover), on two benchmark systems: **PETSTORE** (Java EE 7 / ActiveMQ
Artemis) and **BOOKINGBENCH** (.NET / EF Core / SQL Server).

All server-side energy is measured with Intel RAPL (`/sys/class/powercap`) at
1 Hz. Workload is generated from a separate client host so the generator's own
power is excluded from the reading.

> This package is anonymised for double-blind review. No author, institution,
> host, IP, username, or organisation identifiers are included.

## Layout

```
replication_package/
├── README.md
├── MANIFEST.csv                 # per-cell run inventory (see "Data quality")
├── scripts/                     # analysis + logger scripts
│   ├── rapl_logger.py           # 1 Hz RAPL sampler used to record energy.jsonl
│   ├── make_summary.py          # Experiment 1 per-cell summary (PETSTORE)
│   ├── summarize_slo_petstore.py
│   ├── summarize_slo_bookingbench.py
│   ├── isoslo_crossover.py      # Experiment 2 crossover (L*) computation
│   └── clean_run_filter.py      # recompute summaries over clean runs only
├── experiment1/
│   ├── petstore/{polling,event}/<load>/run*/
│   └── bookingbench/{polling,event}/<load>/run*/
└── experiment2/
    ├── petstore/{polling,event}/<slo|mode>/run*/
    └── bookingbench/isoslo_u{50,100,200,400}_{polling,event}/<slo|mode>/run*/
```

- **Load cells** — `idle`/`u0` (no requests), `u10`,`u25`,`u50`,`u100`,`u200`,
  `u400`,`u1000` concurrent users. Offered rate ≈ users / 10 orders/s.
- **Experiment 1** uses a fixed 5000 ms polling interval.
- **Experiment 2 (petstore)** sweeps the polling SLO target
  (`slo20`…`slo1000` ms) at fixed load u100; the event arm is measured in
  `persistent` and `nonpersistent` broker-durability modes.
- **Experiment 2 (bookingbench)** repeats the SLO sweep across four loads
  (`isoslo_u50`…`u400`) to map the load-dependent crossover.

## Per-run files

Each `run*/` directory contains:

| file            | contents                                                       |
|-----------------|----------------------------------------------------------------|
| `energy.jsonl`  | 1 Hz host RAPL samples: `package/core/dram` joules and watts   |
| `meta.json`     | run parameters (variant, load, poll interval, window, warm-up) |
| `latency.json`  | placed-to-fulfilled latency summary (`p50/p95/p99`, order count)|

`energy.jsonl` is host-level only. The raw per-process attribution list has
been removed during anonymisation; the polling-vs-event comparison in the paper
rests on the idle-subtracted **host** package energy, which is fully preserved.

### Energy metric

Per the paper, per-order energy is not measured per event (it lies below the
1 Hz resolution). Instead, for each run:

```
power_W       = Σ package_joules / Σ elapsed_s      # over the post-warmup window
dynamic_W     = power_W(cell) − power_W(idle cell)  # idle-subtracted
mJ_per_order  = dynamic_W / offered_rate_ordersps × 1000
```

The first `warmup_s` (30 s) of every run is discarded before integration.

## Reproducing the tables

The one script wired to this exact layout is `clean_run_filter.py`. It takes a
variant directory and prints, per cell, the total/clean run counts and the mean
host package power over the clean runs only:

```bash
python3 scripts/clean_run_filter.py experiment1/petstore/polling
python3 scripts/clean_run_filter.py experiment2/bookingbench/isoslo_u100_polling
```

`summary_slo.csv`, where present at a cell-group root, is the pre-computed
per-cell summary (mean/stdev package power, dynamic W, mJ/order, p95) for that
group.

`make_summary.py`, `summarize_slo_*.py` and `isoslo_crossover.py` are the
original pipeline scripts, included for reference; they expect the original
directory names and may need their input paths adjusted to this layout.

## Data quality (`MANIFEST.csv`)

Each cell lists `n_total` and `n_clean`. A run is **clean** when no background
interactive process was present in its measurement window; contaminated runs
carry extra, time-varying host power and should be excluded from energy
statistics. `clean_pkg_W_mean` is the mean host package power over the clean
runs only.

**Important:** clean-run coverage is uneven. Cells with `n_clean = 0` (all
`idle`/`u10` cells, the PETSTORE Experiment 2 sweep, and the BOOKINGBENCH
Experiment 1 cells) do **not** currently have a contamination-free measurement
and require a hands-off re-run before they can back a published figure. Cells
with full clean coverage (e.g. the BOOKINGBENCH iso-SLO grid at u100–u400) are
usable as-is. Always compute reported statistics over clean runs
(`scripts/clean_run_filter.py`).
