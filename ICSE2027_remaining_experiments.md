# ICSE 2027 — Polling vs Event Energy: Remaining Experiments

Deadline: 2026-06-23. Protocol: GSMP (process) + GSMM (model). Publishable case:
JPetStore A/B (this repo) + train-ticket as second case. Edora = anonymized
motivation only.

## PROGRESS 2026-06-18
- **E7 OS-idle floor — DONE.** `e7_osidle.py` reads measured `results_os_idle/`
  (5 runs, IQR-kept 5/5) → common floor = **13.439 W (95% CI ±0.394)**. Per-arm
  app-idle deltas over the floor: polling +0.088, event_persistent −0.056,
  event_nonpersistent −0.472 W. TWO arms read BELOW the no-app floor (impossible)
  → the inter-arm idle spread (≤0.56 W) is *within* the temporal-drift/noise band,
  so the data cannot support a "polling has a higher constant idle overhead"
  claim. Confirms own-idle dynamic_W subtraction is the defensible choice; common
  floor only shifts dynamic_W by a per-arm constant ≤0.5 W and flips no crossover.
  Wrote `results_load_*/summary_slo_osidle.csv` from the real floor.
- **E2 crossover — BLOCKED (config mismatch found).** The polling MAIN sweep
  (`results_load_polling/`, Jun 16) used an OLDER harness (warmup_s=30,
  prewarm_s=180, NO work_iterations, jms_persistent=NA) than the event arm and the
  refine cells (warmup_s=60, work_iterations=50000). Empirically polling
  dynamic_W is discontinuous: u200(main)=3.81 → u250/300/350(refine)=1.65/1.67/2.24
  → u400(main)=4.41 W; the refine points fall BELOW main u10 (3.17), which is
  physically impossible. Throughput parity holds (orders scale, p95~955 ms) so the
  runs are not broken — it is a config/power-regime shift, ~2.3 W. Cannot merge
  the two batches for a crossover fit. The just-finished `chk_polling/` (new
  config) reports polling u400 dynamic ≈1.9 W vs the paper's 4.4 W → the paper's
  Exp3 polling curve and the "polling wins at u400" claim will change after the
  re-measure. **Decision (2026-06-18): re-run the WHOLE polling sweep under the
  canonical config.** `run_polling_recfg.sh` ready → writes
  `results_load_polling_newcfg/` (loads 10..400 incl. 250/300/350, own idle,
  one batch). SUT+sudo handoff, ~5 h. After it lands: `summarize_slo.py
  results_load_polling_newcfg`, then build the E2 crossover (polling_newcfg vs
  event_persistent main+refine) and regenerate E4 stats + the Exp3 paper numbers.

## PROGRESS 2026-06-17 (toward 2026-06-23)
Order followed: E4+E7 (existing data) → E1 → E2 → E3.
- **E4 — DONE.** `analyze_stats.py` → `load_sweep_stats.csv`: 95% CI + Mann-Whitney
  U + Cliff's δ per load. Every polling-vs-event contrast U=0, p≈0.008, |δ|=1;
  δ flips sign +1 (u≤200, event wins) → −1 (u400, polling wins) = crossover.
- **E7 — DONE (analysis) / sudo-gated (OS-idle run).** Found the per-arm idle
  baselines drift monotonically with wall-clock time (13.53→13.38→12.97 W over 9 h
  overnight) — a measurement artifact, not architecture. Own-idle subtraction is
  therefore correct for dynamic_W; cross-arm absolute idle must not be compared.
  `measure_os_idle.sh` ready to anchor a common floor (needs sudo for RAPL).
- **E1 — scripts ready, sudo+~12 h gated.** `run_isoslo_grid.sh` (load × poll-
  interval 2D grid) + `isoslo_crossover.py` (matches polling interval to event p95
  per load, finds iso-SLO N*). Launch when a machine slot + sudo are available.
- **E2 — script ready, sudo+~2 h gated.** `run_crossover_refine.sh` fills
  u250/300/350 for all 3 arms into `*_refine` dirs (Exp3 data untouched).
- **E3 — flow identified.** train-ticket RabbitMQ delivery path = drop-in A/B
  (see E3 below); instrumentation is the remaining work, run in parallel.
- **Paper — DONE.** `paper/experiment3.tex` written + wired into
  `method_experiments.tex`; numbers from the regenerated summaries + stats.

NOTE: E1/E2/E7-run all need (a) interactive sudo for RAPL (root-only powercap)
and (b) the remote loadgen on basement200 + hours of machine time, so they are
hand-offs to launch on the SUT, not runnable from this analysis session.

## Status of the load sweep (Experiment 3) — DONE
- 3 arms × 6 load levels (u10/25/50/100/200/400) × 5 reps + idle baseline each.
- All 90+ runs have non-empty `energy.jsonl` + `latency.json`.
- Loadgen remote (basement200 → SUT 172.25.11.227): client power isolated. Good.
- Throughput parity at every load level (≤0.3% diff in orders across arms).
- Summaries: `summarize_slo.py` → `results_load_{polling,event_persistent,
  event_nonpersistent}/summary_slo.csv`.

### Key finding (raw)
Per-order energy crossover confirmed. Event wins at low/mid load; polling wins at
u400. BUT polling's win is bought with ~960 ms p95 latency (≈ poll interval),
vs 6–21 ms for event. So the crossover is a latency artifact at fixed 1000 ms
polling and must be re-done under an iso-SLO constraint (see E1).

---

## E1 — Iso-SLO 2D grid (poll-interval × load)   [HIGHEST PRIORITY]
**Why:** The load sweep fixes poll interval at 1000 ms, so polling "wins" energy
at high load only by letting p95 latency balloon to ~960 ms. A reviewer will
reject that as unfair. The defensible comparison holds *freshness SLO* constant:
at each load, tune the polling interval to meet the same p95 the event system
achieves, then compare energy.
**Design:** grid = load {25,50,100,200,400} × poll-interval {20,50,100,200,500,
1000} ms, 5 reps. We already have a slo sweep at u100 only — extend to all loads.
**Output:** for each load, energy at iso-SLO (e.g. p95 ≤ 100 ms). Hypothesis: at
iso-SLO polling never beats event, OR the crossover load shifts much higher.
**Effort:** reuses `run_slo_sweep.sh`; wrap it in a load loop. ~1 day machine time.

## E2 — Tighten the crossover  [HIGH]
**Why:** crossover sits between u200 (event wins) and u400 (polling wins) — a big
unsampled gap. Need the crossover load with a CI to state it as a result.
**Design:** add u250, u300, u350 for all 3 arms, 5 reps. Fit dynamic_W(load) per
arm, report crossover load ± CI.
**Effort:** 9 extra cells × 5 reps × ~6 min ≈ half a day.

## E3 — Second case system: train-ticket  [HIGH — external validity]
**Why:** single app (JPetStore/WildFly) + single workload = weak generalizability,
the #1 ICSE reviewer objection. train-ticket (microservices) is already cloned in
`/home/hki/train-ticket/` and is publishable.
**Design:** pick one order/booking flow, implement polling vs event variants (or
identify existing async path), repeat E2-scale load sweep. Even a *reduced* grid
(3 loads × 2 arms × 5 reps) on a second system materially strengthens the claim.
**Effort:** largest item — instrumentation is the cost. Start now in parallel.

**FLOW IDENTIFIED (2026-06-17): the delivery-fulfilment path is a drop-in A/B.**
train-ticket already ships the *event* arm via RabbitMQ:
  producer `ts-preserve-service` / `ts-food-service` → `mq/RabbitSend.java`
  → queue (`config/Queues.java`) → consumer `ts-delivery-service`
  `mq/RabbitReceive.java#process()` (`@RabbitListener`) → `deliveryRepository.save()`.
This is the same place-then-fulfil shape as JPetStore order placement (enqueue a
delivery, fulfil by persisting). To add the *polling* arm: have the producer write
the delivery request to a `pending_delivery` table and replace the
`@RabbitListener` in ts-delivery-service with a `@Scheduled(fixedDelay=interval)`
poller that scans + processes pending rows (interval = the freshness knob, exactly
as in JPetStore). Drive load with the existing remote locust against the
preserve/booking endpoint; measure ts-delivery-service (and its DB) with the same
`rapl_measure.py`. Stack runs via `docker-compose.yml` — RAPL must measure on the
SUT host, so pin the delivery container (and RabbitMQ/DB) to the measured machine.
**Reduced first cut:** loads {low, mid, high} × {polling@matched-interval, event}
× 5 reps, mirroring E2, to test whether the JPetStore crossover *direction*
replicates on a microservice/RabbitMQ stack (different broker, different runtime).

## E4 — Statistical rigor  [MEDIUM — cheap, do regardless]
**Why:** currently mean ± stdev only. ICSE expects CIs + significance + effect size.
**Design:** add 95% CI (or bootstrap) per cell; Mann-Whitney U (polling vs event)
per load; Cliff's delta effect size. Randomize run order across arms/loads and
interleave (not all-polling-then-all-event) to remove thermal/time-of-day drift.
Consider n=10 for the cells near the crossover. Extend `summarize_slo.py`.
**Effort:** mostly analysis code; re-run only crossover cells with interleaving.

## E5 — Construct validity: wall-power cross-check of RAPL  [MEDIUM]
**Why:** RAPL covers CPU package + DRAM only; reviewers ask about whole-system
power. We have scaphandre cross-validation (host level agreed +1.4%); add an
external wall meter for a subset to bound RAPL's coverage gap.
**Design:** for 2 loads × 2 arms, log wall power (external meter) alongside RAPL;
report RAPL/wall ratio. Discuss in Threats to Validity even if small.

## E6 — Workload arrival pattern (burstiness)  [MEDIUM — strong insight]
**Why:** the polling-vs-event tradeoff is fundamentally about *when* work arrives.
Steady arrival (current) is the case least favorable to event. Bursty arrival
should widen event's lead (polling wastes cycles between bursts).
**Design:** same loads, but arrival = {steady, bursty (on/off), diurnal}. Report
how the crossover load moves with burstiness. This turns a single number into a
*characterization* — more publishable.

## E7 — Methodological note: baseline definition  [MEDIUM — must address]
**Why:** dynamic_W subtracts each arm's *own* app-deployed-idle baseline. But the
polling app's "idle" (13.53 W) already includes constant DB polling, while event
idle (12.97 W) does not. Subtracting each arm's own idle therefore *removes
polling's fixed overhead* from "dynamic" and understates polling cost.
**Action:** report BOTH (a) dynamic over a common OS-idle baseline (no app), and
(b) the per-arm app-idle delta (13.53 vs 12.97 W is itself a result: polling's
constant overhead). Re-measure a no-app OS-idle baseline once.

---

## Suggested ordering before 2026-06-23
1. E4 + E7 analysis on existing data (today — no new runs).
2. E1 iso-SLO grid (the headline fair comparison).
3. E2 crossover tightening (cheap, runs alongside E1).
4. E3 train-ticket instrumentation in parallel (longest pole).
5. E5/E6 if time permits; otherwise frame as future work in the paper.
