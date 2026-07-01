#!/usr/bin/env python3
"""
Read RAPL energy counters directly and attribute joules/watts per process.
Outputs one JSONL record per second to stdout.

Requires root (sudo) to read /sys/class/powercap energy counters.
"""

import json
import os
import sys
import time

RAPL_DOMAINS = {
    "package": "/sys/class/powercap/intel-rapl:0/energy_uj",
    "core":    "/sys/class/powercap/intel-rapl:0:0/energy_uj",
    "dram":    "/sys/class/powercap/intel-rapl:0:1/energy_uj",
}

CLOCK_TICKS = os.sysconf("SC_CLK_TCK")


def read_energy_uj():
    result = {}
    for name, path in RAPL_DOMAINS.items():
        with open(path) as f:
            result[name] = int(f.read().strip())
    return result


def read_max_energy_uj():
    with open("/sys/class/powercap/intel-rapl:0/max_energy_range_uj") as f:
        return int(f.read().strip())


def delta_uj(prev, curr, max_uj):
    """Handle counter wraparound."""
    return {
        k: (curr[k] - prev[k]) if curr[k] >= prev[k] else (max_uj - prev[k] + curr[k])
        for k in prev
    }


def read_proc_cputime(pid):
    """Return total CPU ticks (utime + stime) for a pid, or None if gone."""
    try:
        with open(f"/proc/{pid}/stat") as f:
            fields = f.read().split()
        # fields[13]=utime, [14]=stime (0-indexed)
        return int(fields[13]) + int(fields[14])
    except (FileNotFoundError, ProcessLookupError, IndexError):
        return None


def read_proc_info(pid):
    """Return (exe, cmdline) for a pid."""
    try:
        exe = os.readlink(f"/proc/{pid}/exe")
    except OSError:
        exe = ""
    try:
        with open(f"/proc/{pid}/cmdline") as f:
            cmdline = f.read().replace("\x00", " ").strip()
    except OSError:
        cmdline = ""
    return exe, cmdline


def list_pids():
    return [int(p) for p in os.listdir("/proc") if p.isdigit()]


def main():
    interval = 1.0
    max_uj = read_max_energy_uj()

    prev_energy = read_energy_uj()
    prev_cpu = {pid: read_proc_cputime(pid) for pid in list_pids()}
    prev_time = time.monotonic()

    while True:
        time.sleep(interval)

        now = time.monotonic()
        elapsed = now - prev_time

        curr_energy = read_energy_uj()
        curr_pids = list_pids()
        curr_cpu = {pid: read_proc_cputime(pid) for pid in curr_pids}
        curr_time = now

        d_uj = delta_uj(prev_energy, curr_energy, max_uj)
        package_joules = d_uj["package"] / 1e6
        core_joules    = d_uj["core"]    / 1e6
        dram_joules    = d_uj["dram"]    / 1e6

        # Total CPU ticks across all processes in the interval
        total_delta_ticks = 0
        proc_deltas = {}
        for pid in curr_pids:
            c = curr_cpu.get(pid)
            p = prev_cpu.get(pid)
            if c is not None and p is not None:
                delta = c - p
                if delta > 0:
                    proc_deltas[pid] = delta
                    total_delta_ticks += delta

        # Build per-process entries attributed by CPU share
        processes = []
        for pid, delta_ticks in proc_deltas.items():
            share = delta_ticks / total_delta_ticks if total_delta_ticks > 0 else 0
            exe, cmdline = read_proc_info(pid)
            processes.append({
                "pid":            pid,
                "exe":            exe,
                "cmdline":        cmdline,
                "cpu_ticks":      delta_ticks,
                "cpu_share":      round(share, 6),
                "package_joules": round(package_joules * share, 6),
                "core_joules":    round(core_joules * share, 6),
                "dram_joules":    round(dram_joules * share, 6),
                "package_watts":  round(package_joules * share / elapsed, 6),
                "core_watts":     round(core_joules * share / elapsed, 6),
                "dram_watts":     round(dram_joules * share / elapsed, 6),
            })

        processes.sort(key=lambda p: p["package_joules"], reverse=True)

        record = {
            "timestamp":         round(time.time(), 3),
            "elapsed_s":         round(elapsed, 4),
            "host": {
                "package_joules": round(package_joules, 6),
                "core_joules":    round(core_joules, 6),
                "dram_joules":    round(dram_joules, 6),
                "package_watts":  round(package_joules / elapsed, 3),
                "core_watts":     round(core_joules / elapsed, 3),
                "dram_watts":     round(dram_joules / elapsed, 3),
            },
            "processes": processes,
        }

        print(json.dumps(record), flush=True)

        prev_energy = curr_energy
        prev_cpu    = curr_cpu
        prev_time   = curr_time


if __name__ == "__main__":
    main()
