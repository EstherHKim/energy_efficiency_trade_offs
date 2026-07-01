# Experiment 3 (re-scoped): Arrival Burstiness

**Why this replaces the old load-crossover Exp 3.** The previous Exp 3 (load sweep
at a fixed interval -> "load crossover N*") (a) duplicates Exp 1's design (vary load
at a fixed interval) and (b) its headline N* is a freshness artifact that collapses
once polling and event are measured under a matched config (see
`ICSE2027_remaining_experiments.md` and the `results_load_polling_newcfg` re-measure).
A reviewer interested in the energy/freshness trade-off will instead ask the deeper
question both Exp 1 and Exp 2 leave open: **all prior cells use a steady arrival
process, which is the case most favourable to polling.** Real traffic (and the
motivating Edora booking flow) is bursty/diurnal and mostly idle. Exp 3 now makes
the **arrival pattern** the independent variable.

## Research question
**RQ4 (burstiness).** At a fixed mean rate and fixed poll interval, how does the
energy/freshness trade-off shift as arrivals become burstier? Hypothesis: steady
load is polling's best case; as burstiness rises, polling's p95 freshness degrades
sharply (backlog builds during a burst and drains only on the next ticks) while its
energy is ~flat, whereas event holds p95 ~flat and its energy tracks the (unchanged)
total work -- so event's freshness advantage widens and, under an iso-SLO lens,
polling would need a tighter (costlier) interval to survive bursts.

## Design (primary: fixed interval)
- **Held constant:** mean rate `MEAN_RATE=10` orders/s (= u100, the Exp 2 load);
  poll interval = 1000 ms (polling arm); single warm JVM per arm; per-run DB reset;
  remote loadgen on basement200; own-idle baseline per arm.
- **Independent variable:** arrival pattern, equal mean, different concentration:

  | setting  | pattern | peak/mean | peak rate | OFF fraction | shape |
  |----------|---------|-----------|-----------|--------------|-------|
  | steady   | steady  | 1x        | 10/s      | 0%           | flat (= Exp 1/2 u100) |
  | burst4   | bursty  | 4x        | 40/s      | 75%          | ON 15 s / OFF 45 s, period 60 s |
  | burst10  | bursty  | 10x       | 100/s     | 90%          | ON 6 s / OFF 54 s, period 60 s |
  | diurnal  | diurnal | 1.8x      | 18/s      | 0%           | sinusoid, amp 0.8, period 60 s |

  (All verified to integrate to exactly 10.0/s over a whole period. Peak 100/s is
  well within polling's ~500/s fulfilment capacity at 1000 ms, so no arm saturates;
  bursts cause backlog+drain, not collapse.)
- **Window:** 360 s = 6 periods (mean is exact only over whole periods; the harness
  refuses a `DURATION` that is not a multiple of `BURST_PERIOD`). Warm-up 60 s.
- **Reps:** n=5 per cell (current stage). Bump the burstiest cell to n=10 if its
  freshness CV is high.
- **Arms:** JPetStore polling@1000 ms + event PERSISTENT (publishable case) first;
  then the .NET BookingBench replication (mirror Exp 1/2) for cross-stack evidence.

### Optional stronger follow-up (iso-SLO under burst)
For each pattern, tune the polling interval to meet a target p95 and measure the
energy cost of "surviving the burst". Expected: the interval polling needs (and thus
its energy) rises with burstiness while event is unchanged -> the crossover moves
toward event as traffic gets burstier. Run only if the primary lands with time left.

## Metrics
Per arm x pattern: dynamic package power (W, over own idle), mJ/fulfilled order,
p95/p99 placed->fulfilled freshness, fulfilled rate (equal-mean check), failures.

## Artifacts (this repo)
- `locustfile_burst.py` -- fixed user pool, time-varying lambda(t) (steady/bursty/
  diurnal), Poisson jitter, equal mean. Env: `BURST_PATTERN, MEAN_RATE,
  BURST_FACTOR, BURST_PERIOD, DIURNAL_AMP, BURST_SEED`.
- `measure_burst_sweep.sh` -- sweeps the patterns at fixed mean+interval; scp's the
  locustfile to the generator, aligns the window to the period, records pattern in
  `meta.json`. Output `results_burst_<variant>/<pattern>/run<n>/`.
- `summarize_burst.py` -- energy + freshness per pattern, equal-mean check, and a
  polling-vs-event comparison table.

## How to RUN (hand-off: needs the SUT + sudo for RAPL + basement200)
Two terminals on the SUT (172.25.11.227), exactly like the Exp 1/3 load sweep.

```bash
# --- POLLING arm ---
# Terminal A (start once, leave running):
PETSTORE_POLL_INTERVAL_MS=1000 ./run_polling.sh
# Terminal B (measure; ~ (60+360)*5*5cells/3600 ~= 3 h incl. idle):
./measure_burst_sweep.sh petstore-polling          # -> results_burst_polling/

# --- EVENT arm ---
# Terminal A:
PETSTORE_JMS_PERSISTENT=true ./run_event.sh
# Terminal B:
./measure_burst_sweep.sh petstore-event            # -> results_burst_event/

# --- analyse ---
python3 summarize_burst.py results_burst_polling results_burst_event
```
Tunable via env, e.g. `MEAN_RATE=40 REPS=10 ./measure_burst_sweep.sh petstore-polling`

**Run provenance (2026-06-24).** Both arms run, n=5. The EVENT arm was launched
with `PETSTORE_JMS_PERSISTENT=true ./run_event.sh` (durable JMS, message persisted
to the ActiveMQ journal — at-least-once delivery), confirmed from the launch
command. Report event energy as "durable JMS"; the persistence (per-message fsync)
cost is included by design. NOTE: the early run's meta.json recorded
`jms_persistent:"NA"` because the env var lived in Terminal A's (server) shell, not
Terminal B's (measure) shell — a logging gap, not a config issue. Fixed afterwards:
`run_{event,polling}.sh` now write `.server_runtime.json` at startup and
`measure_burst_sweep.sh` reads it, so future meta records the real setting.
Event idle baseline was noisy (pkg_stdev ~0.74 W); refresh it with
`./remeasure_event_idle.sh` before quoting ABSOLUTE event mJ/order.
to repeat at the u400 mean, or `SETTINGS="steady:steady:1 burst10:bursty:10" ...`
for a quick subset. **Sanity-check first** with `DURATION=120 BURST_PERIOD=60 REPS=1`
and confirm `summarize_burst.py`'s equal-mean spread is < 5%.

## Planned exp3.tex structure (write AFTER data lands)
1. RQ4 + rationale (steady = polling's best case; trade-off hinges on *when* work
   arrives; ties to Edora's diurnal load).
2. Design (table above) + equal-mean control statement.
3. Results: one table (dyn W, mJ/order, p95, p99 per arm x pattern) + one figure
   (p95 vs burstiness for both arms, or energy-vs-freshness Pareto per pattern).
   Expected narrative: event's p95 flat across patterns; polling's p95 climbs with
   burstiness while its energy is ~flat; event's energy ~flat (work unchanged).
4. (If run) iso-SLO-under-burst panel.
5. .NET BookingBench replication (cross-stack direction).
6. Threats: peak within capacity (no saturation); window = whole periods; n=5;
   mean-rate matched (report the equal-mean spread); single SUT; closed pool size.

## Downstream tex to reconcile (only after Exp 3 is rewritten)
`discussion.tex, conclusion.tex, method.tex, usecase_edora.tex, fig_storyline.tex,
method_experiments.tex` all reference the old load crossover `N*`. The narrative
becomes: the crossovers are `L*` (freshness, Exp 2) and the **burstiness** axis
(Exp 3); the fixed-interval load "crossover" is reframed as the steady-load,
own-idle artifact that Exp 1 already covers.
