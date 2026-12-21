"""Verdicts and the results table for test_launch_cpu_resumed_agents.py (INC-705).

Pure functions over the per-trial metric dicts; the two rules are stated in the test's docstring.
"""

from __future__ import annotations

import math
import statistics

P95_LIMIT_MS = 200.0
CPU_LIMIT_PCT = 100.0

METRICS = (
    ("app_cpu_0_5", "App CPU 0-5 s (% of one core)"),
    ("app_cpu_5_15", "App CPU 5-15 s (%)"),
    ("app_cpu_15_30", "App CPU 15-30 s (%)"),
    ("tree_cpu_0_5", "Process tree CPU 0-5 s (%)"),
    ("tree_cpu_5_15", "Process tree CPU 5-15 s (%)"),
    ("tree_cpu_15_30", "Process tree CPU 15-30 s (%)"),
    ("main_samples", "Main-thread round trips completed, 0-15 s"),
    ("main_blocked_s", "Main thread blocked (sum of round trips over 100 ms), 0-15 s (s)"),
    ("main_p50_ms", "Main-thread round trip p50, 0-15 s (ms)"),
    ("main_p95_ms", "Main-thread round trip p95, 0-15 s (ms)"),
    ("main_max_ms", "Main-thread round trip max, 0-15 s (ms)"),
    ("main_late_samples", "Main-thread round trips completed, 15-30 s"),
    ("main_late_blocked_s", "Main thread blocked (sum of round trips over 100 ms), 15-30 s (s)"),
    ("main_late_p50_ms", "Main-thread round trip p50, 15-30 s (ms)"),
    ("main_late_p95_ms", "Main-thread round trip p95, 15-30 s (ms)"),
    ("main_late_max_ms", "Main-thread round trip max, 15-30 s (ms)"),
    ("ping_p50_ms", "system.ping p50, off main, 0-15 s (ms)"),
    ("ping_p95_ms", "system.ping p95, off main, 0-15 s (ms)"),
    ("ping_max_ms", "system.ping max, off main, 0-15 s (ms)"),
    ("socket_ready_s", "Socket accepting after launch (s)"),
    ("resumed", "Agents resumed within 30 s"),
    ("first_resume_s", "First agent start (s)"),
    ("last_resume_s", "Last agent start (s)"),
    ("first_work_s", "First agent work start (s)"),
    ("last_work_s", "Last agent work start (s)"),
    ("last_burn_done_s", "Last agent done with its 1.5 s startup work (s)"),
)


def summarize(values):
    clean = [v for v in values if isinstance(v, (int, float)) and not math.isnan(v)]
    if not clean:
        return None
    return statistics.median(clean), min(clean), max(clean)


def fmt(stat):
    if stat is None:
        return "n/a"
    median, low, high = stat
    return f"{median:.1f} ({low:.1f}-{high:.1f})"


def _stat(trials, key):
    return summarize([t.get(key, math.nan) for t in trials])


def _range_above(low_trials, high_trials, key):
    a, b = _stat(low_trials, key), _stat(high_trials, key)
    return a is not None and b is not None and b[1] > a[2]


def verdict(by_arm, low_arm, high_arm):
    """The pre-registered rule: "problem" or "no problem", and the reasons."""
    lo, hi = by_arm[low_arm], by_arm[high_arm]
    reasons = []
    p95 = _stat(hi, "main_p95_ms")
    if p95 is not None and p95[0] > P95_LIMIT_MS and _range_above(lo, hi, "main_p95_ms"):
        reasons.append(f"(a) median main-thread p95 {p95[0]:.0f} ms > {P95_LIMIT_MS:.0f} ms, range above {low_arm}")
    cpu_lo, cpu_hi = _stat(lo, "app_cpu_0_5"), _stat(hi, "app_cpu_0_5")
    if (cpu_lo is not None and cpu_hi is not None and cpu_hi[0] > 2 * cpu_lo[0]
            and cpu_hi[0] > CPU_LIMIT_PCT and _range_above(lo, hi, "app_cpu_0_5")):
        reasons.append(f"(b) median app CPU 0-5 s {cpu_hi[0]:.0f}% > 2x {cpu_lo[0]:.0f}% and > {CPU_LIMIT_PCT:.0f}%, "
                       f"range above {low_arm}")
    return ("problem" if reasons else "no problem"), reasons


def cause_verdict(by_arm, base_arm, deferred_arm):
    """The second rule: "contention" or "overlap", and the reason."""
    base, deferred = by_arm[base_arm], by_arm[deferred_arm]
    p95, base_p95 = _stat(deferred, "main_late_p95_ms"), _stat(base, "main_late_p95_ms")
    if p95 is None or base_p95 is None:
        return "no verdict", ["no main-thread round trips over 15-30 s"]
    detail = (f"{deferred_arm} median main-thread p95 over 15-30 s {p95[0]:.0f} ms "
              f"({p95[1]:.0f}-{p95[2]:.0f}), {base_arm} {base_p95[0]:.0f} ms ({base_p95[1]:.0f}-{base_p95[2]:.0f})")
    if p95[0] > P95_LIMIT_MS and _range_above(base, deferred, "main_late_p95_ms"):
        return "contention", [detail + f": above {P95_LIMIT_MS:.0f} ms and range above {base_arm}"]
    return "overlap", [detail]


def write_table(write, arms, trials):
    write("| Metric | " + " | ".join(arms) + " |")
    write("|---" * (len(arms) + 1) + "|")
    for key, label in METRICS:
        write(f"| {label} | " + " | ".join(fmt(_stat(trials[arm], key)) for arm in arms) + " |")
