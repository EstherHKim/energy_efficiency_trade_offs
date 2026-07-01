"""
Burstiness workload for Experiment 3 (arrival-pattern sweep), polling-vs-event.

WHY THIS FILE EXISTS
--------------------
Experiments 1-2 hold the *arrival process* steady (de-synchronised constant rate)
and vary either load or freshness. Steady arrival is the case most favourable to
polling: every fixed-interval scan always finds a full batch to amortise over.
Real services (and the motivating Edora booking flow) are bursty / diurnal and
mostly idle. This file makes the ARRIVAL PATTERN the independent variable while
holding the MEAN offered rate constant, so Experiment 3 can ask: as traffic gets
burstier, does event's freshness/energy advantage grow?

METHOD
------
Order placement (POST /orders) returns 202 immediately -- fulfilment is async --
so the arrival process is open-loop and is NOT throttled by server fulfilment
speed. We therefore keep a FIXED pool of `-u N` users (no spawn/despawn during the
run, so no Locust ramping artefacts) and shape the *aggregate* instantaneous
arrival rate lambda(t) by THINNING (Lewis-Shedler): every user is paced at the
constant PEAK rate, generating candidate arrivals at lambda_peak, and each
candidate is accepted with probability lambda(t)/lambda_peak (else the POST is
skipped). Accepted arrivals then form an inhomogeneous Poisson process with
intensity lambda(t):

    per-user mean wait = N / lambda_peak ;  accept w.p. lambda(t)/lambda_peak

This makes OFF phases truly zero (no recheck floor leaking orders) and the diurnal
trough unbiased. The three patterns all integrate to the SAME mean rate over a
whole number of periods, so throughput is matched and only the *temporal
concentration* of arrivals differs.

Patterns (env BURST_PATTERN):
  steady   lambda(t) = R                                   (= Exp 1/2 baseline)
  bursty   ON at R*B for P/B seconds, OFF (0) for the rest (duty = 1/B -> mean R)
  diurnal  lambda(t) = R * (1 + A*sin(2*pi*t/P))           (mean R over full periods)

Env knobs (with defaults):
  BURST_PATTERN  steady|bursty|diurnal   (default steady)
  MEAN_RATE      aggregate mean orders/s (default 10.0)
  BURST_FACTOR   peak/mean for bursty    (default 4.0; duty = 1/factor)
  BURST_PERIOD   pattern period seconds  (default 60.0)
  DIURNAL_AMP    sinusoid amplitude 0..1 (default 0.8)
  BURST_SEED     RNG seed                (default 0 -> per-user random)

Size `-u N` (the pool) at or above the PEAK rate so per-user wait stays >= ~1 s at
the peak (N >= MEAN_RATE*BURST_FACTOR). The measurement window MUST span an integer
number of BURST_PERIODs for the mean to be exact (the harness enforces this).

    locust -f locustfile_burst.py --host http://SUT:8080/petstore-polling/rest \
        --headless -u 120 -r 120 -t 360s --only-summary --csv out
"""
import math
import os
import random
import time

from locust import HttpUser, task

PATTERN      = os.environ.get("BURST_PATTERN", "steady").strip().lower()
MEAN_RATE    = float(os.environ.get("MEAN_RATE", "10"))
BURST_FACTOR = float(os.environ.get("BURST_FACTOR", "4"))
BURST_PERIOD = float(os.environ.get("BURST_PERIOD", "60"))
DIURNAL_AMP  = float(os.environ.get("DIURNAL_AMP", "0.8"))
BURST_SEED   = int(os.environ.get("BURST_SEED", "0"))

# Wall-clock origin shared by every greenlet so lambda(t) is phase-aligned.
_T0 = time.time()


def lambda_of_t(t):
    """Aggregate target arrival rate (orders/s) at elapsed time t (s)."""
    if PATTERN == "steady":
        return MEAN_RATE
    if PATTERN == "bursty":
        # ON at R*B for the first P/B of each period, OFF (0) for the remainder.
        # duty = 1/B  ->  mean = (R*B)*(1/B) = R.
        phase = (t % BURST_PERIOD) / BURST_PERIOD          # 0..1 within period
        on_frac = 1.0 / BURST_FACTOR
        return MEAN_RATE * BURST_FACTOR if phase < on_frac else 0.0
    if PATTERN == "diurnal":
        return MEAN_RATE * (1.0 + DIURNAL_AMP * math.sin(2.0 * math.pi * t / BURST_PERIOD))
    raise ValueError("BURST_PATTERN must be steady|bursty|diurnal, got %r" % PATTERN)


def lambda_peak():
    """Supremum of lambda(t) over a period; the rate users are paced at so that
    thinning (accept w.p. lambda(t)/peak) reproduces lambda(t) exactly."""
    if PATTERN == "steady":
        return MEAN_RATE
    if PATTERN == "bursty":
        return MEAN_RATE * BURST_FACTOR
    if PATTERN == "diurnal":
        return MEAN_RATE * (1.0 + DIURNAL_AMP)
    raise ValueError("BURST_PATTERN must be steady|bursty|diurnal, got %r" % PATTERN)


_LAMBDA_PEAK = lambda_peak()


class OrderUser(HttpUser):
    def on_start(self):
        # Per-user RNG: reproducible across runs when BURST_SEED != 0, otherwise
        # independent streams so the N users do not fire in lock-step.
        if BURST_SEED:
            self._rng = random.Random(BURST_SEED + id(self) % 100000)
        else:
            self._rng = random.Random()

    def wait_time(self):
        # Pace every user at the constant PEAK rate, then thin in place_order:
        # candidates arrive at lambda_peak and are accepted w.p. lambda(t)/peak,
        # so accepted arrivals form a proper inhomogeneous Poisson process with
        # intensity lambda(t) -- exact mean over whole periods, and OFF is truly 0
        # (no recheck floor leaking orders).
        n = max(1, self.environment.runner.user_count or
                   getattr(self.environment.parsed_options, "num_users", 1) or 1)
        mean_wait = n / _LAMBDA_PEAK       # N users together emit ~peak candidates/s
        return self._rng.expovariate(1.0 / mean_wait)

    @task
    def place_order(self):
        # Thinning: accept this candidate w.p. lambda(t)/peak; otherwise skip the
        # POST entirely (no order, no fulfilment work) so the realised arrival rate
        # tracks lambda(t). Fixed itemId/quantity -> identical fulfilment work per
        # accepted order; 202 Accepted, order persisted PENDING. Same endpoint/
        # host-root contract as locustfile_orders.py, so only the *pattern* differs.
        lam = lambda_of_t(time.time() - _T0)
        if lam < _LAMBDA_PEAK and self._rng.random() >= lam / _LAMBDA_PEAK:
            return                         # rejected by thinning -> no arrival
        self.client.post("/orders?itemId=1000&quantity=1", name="POST /orders")
