# Petstore_event — Polling vs Event architecture energy comparison

Two versions of the **same** application (the classic agoncal Java EE 7 Petstore,
reused as-is) that differ in **one** thing: how an order is fulfilled after it is
placed. This isolates the architectural variable for an energy-efficiency study,
following the GSMM guard rail *"keep everything equal, exchange only the part of
interest."*

| | `petstore_polling` (A) | `petstore_event` (B) |
|---|---|---|
| Order placement | `POST /rest/orders` → persist **PENDING** | identical |
| Fulfilment trigger | **DB polling** — a singleton EJB timer scans for PENDING orders every `PETSTORE_POLL_INTERVAL_MS` | **JMS message + MDB** — placing an order publishes an event; a message-driven bean consumes it and fulfils immediately |
| Fulfilment work | `OrderFulfillmentService.fulfill()` — **identical in both** | identical |
| WildFly profile | `standalone.xml` (default) | `standalone-full.xml` (messaging required) |
| Context root | `/petstore-polling` | `/petstore-event` |
| Mirrors Edora | polling worker / MassTransit-SQL polling | MassTransit event bus |

## What was added to the original agoncal code (shared, identical in both)

The original app is a synchronous monolith with **no** polling and **no** events,
so the producer→consumer seam had to be introduced. Nothing in the original code
was removed — only these additions, identical in both versions:

- `model/PurchaseOrder.java` — added a `status` field (`PENDING` → `FULFILLED`),
  `FIND_BY_STATUS` named query, and status constants.
- `service/PurchaseOrderService.java` — added `submitOrder(itemId, quantity)`,
  a lightweight path that reuses the existing `createOrder()` (seeded customer
  1000 = `admin`, one order line) and leaves the order PENDING.
- `service/OrderFulfillmentService.java` — **the shared fulfilment step.** Performs
  a fixed amount of CPU work (`PETSTORE_WORK_ITERATIONS`) and marks the order
  FULFILLED. This is the workload held equal across both versions.
- `rest/PurchaseOrderEndpoint.java` — REST entry point for the workload generator
  (`POST /rest/orders`, `GET /rest/orders/{id}`, `GET /rest/orders/stats`).
  The original app could only place orders via the JSF web UI.

The **only** difference between the two versions:

- A: `fulfillment/OrderPollingTimer.java` — `@Singleton @Startup` interval timer.
- B: `messaging/OrderEventPublisher.java` (`@JMSDestinationDefinition` queue + JMS
  producer) and `messaging/OrderFulfillmentMDB.java` (MDB). The endpoint in B adds
  one line: `eventPublisher.publishOrderPlaced(id)`.

## Requirements

- **Java 8** to RUN WildFly (WildFly 10.1 cannot boot on JDK 9+). The WARs are
  compiled to Java 8 bytecode (`maven.compiler.target=1.8`), so they load on a
  Java 8 server. Maven build itself runs fine on the JDK on your PATH.
- WildFly 10.1 (bundled at `../petstore_legacy/wildfly`).

## Build

```bash
cd petstore_polling && mvn -o clean package -DskipTests   # -> target/petstore-polling.war
cd ../petstore_event && mvn -o clean package -DskipTests  # -> target/petstore-event.war
```

Both currently build successfully (≈9.6 MB WARs).

## Run

The run scripts pin Java 8 (override with `PETSTORE_JAVA8_HOME=/path/to/jdk8`),
deploy the WAR, and start WildFly with the correct profile. Run only ONE at a
time (both bind port 8080).

```bash
# Version A — polling (default profile)
PETSTORE_POLL_INTERVAL_MS=1000 PETSTORE_WORK_ITERATIONS=50000 ./run_polling.sh

# Version B — event (full profile, JMS enabled)
PETSTORE_WORK_ITERATIONS=50000 ./run_event.sh
```

## Smoke test

```bash
./smoke_test.sh petstore-polling 20   # places 20 orders, prints pending/fulfilled
./smoke_test.sh petstore-event   20
# expect: {"pending":0,"fulfilled":20} after a few seconds
```

## Experimental knobs

| Variable | Default | Meaning |
|---|---|---|
| `PETSTORE_WORK_ITERATIONS` | 50000 | CPU work per order — **hold equal across versions** |
| `PETSTORE_POLL_INTERVAL_MS` | 1000 | (A only) how often the timer scans the DB |

## Energy measurement

Reuse the existing harness in the parent `petstore/` directory: `rapl_measure.py`
(RAPL logging) and `rapl_stats.py` (analysis). The Locust workload for this
experiment is `../petstore_test/locustfile_orders.py` (POST /orders at a fixed
1 req/s per user).

### Automated experiment

`run_experiment.sh` sweeps workload levels **0, 10, 100, 1000** users, repeats
each **5** times, and records RAPL energy + Locust throughput per run. Start the
server first (other window), then:

```bash
./run_polling.sh                      # window 1 — start version A
./run_experiment.sh petstore-polling  # window 2 — sweep + measure (asks sudo once for RAPL)
# then stop A, start B, repeat:
./run_event.sh
./run_experiment.sh petstore-event
```

Results layout (separate per version/level/run, for later analysis):

```
results_experiment_<polling|event>/u<users>/run<n>/
    energy.jsonl          RAPL 1 Hz log (includes WARMUP — skip in analysis)
    locust_stats.csv …    throughput / latency (load runs only)
    stats_before/after.json   order counts → useful-work = fulfilled delta
    meta.json             level, run, durations, knobs, timestamp
```

Timing knobs (env): `WARMUP` (30s, discarded), `DURATION` (600s measured),
`REPS` (5), `USER_LEVELS` ("0 10 100 1000"), `SPAWN_RATE`, `COOLDOWN`.
One version ≈ 3.6 h at defaults. Quick pipeline check:
`WARMUP=10 DURATION=60 REPS=1 ./run_experiment.sh petstore-polling`.

> `u0` is the idle scenario (server up, no requests). Analysis: subtract the u0
> baseline; for per-process energy use the WildFly `java` PID share in
> `energy.jsonl` (host-level also includes Locust if run on the same machine).

## Status — both versions verified end-to-end (Java 8 / WildFly 10.1)

| check | A (polling) | B (event) |
|---|---|---|
| Build (Java 8 bytecode) | ✅ | ✅ |
| Deploys cleanly | ✅ `.deployed` | ✅ `.deployed` |
| `POST /orders` → 202 PENDING | ✅ | ✅ |
| 20 orders → all FULFILLED | ✅ `{"pending":0,"fulfilled":20}` | ✅ `{"pending":0,"fulfilled":20}` |
| Fulfilment trigger confirmed | ✅ timer runs `FIND_BY_STATUS` | ✅ `OrderQueue` bound + `OrderFulfillmentMDB` started |

Observed behavioural difference (right after placing 20 orders, before the wait):
- **A (polling):** `{"pending":17,"fulfilled":3}` — fulfilment lags the 500 ms poll cycle.
- **B (event):** `{"pending":0,"fulfilled":20}` — the MDB fulfils each order the instant its message arrives.

### Notes for running
- Run on **Java 8** (`JAVA`/`JAVA_HOME` are pinned in the run scripts). On a box
  whose default `java` is 21, WildFly 10.1 will not boot.
- The bundled WildFly also has the original `applicationPetstore.war` deployed,
  which shares the same persistence unit / `ExampleDS`. **Undeploy it** (move it
  out of `wildfly/standalone/deployments/`) before deploying these, or the second
  app fails with `Table "CATEGORY" already exists`. The run scripts only remove
  the *other* petstore version, not the legacy app.
- `hibernate.show_sql` is set to `false` (was `true`) — important for clean energy
  measurement.
