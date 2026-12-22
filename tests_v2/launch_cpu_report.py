"""Verdicts and the results table for test_launch_cpu_resumed_agents.py (INC-705).

Pure functions over the per-trial metric dicts; the rule is stated in the test's docstring.
"""

from __future__ import annotations

import math
import statistics

P95_LIMIT_MS = 200.0
CPU_LIMIT_PCT = 100.0
# Every trial must have these: a missing one is a harness error, never a pass.
REQUIRED_METRICS = ("app_cpu_0_5", "app_cpu_5_15", "app_cpu_15_30", "tree_cpu_0_5", "tree_cpu_5_15",
                    "tree_cpu_15_30", "main_p95_ms", "main_late_p95_ms")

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


def _finite(value):
    return isinstance(value, (int, float)) and math.isfinite(value)


def coverage_problems(by_arm, arms, trials_per_arm):
    """What keeps the rule from reading every trial: missing trials or missing measurements."""
    problems = []
    for arm in arms:
        trials = by_arm[arm]
        if len(trials) < trials_per_arm:
            problems.append(f"{arm}: {len(trials)} of {trials_per_arm} trials")
        for index, trial in enumerate(trials, 1):
            missing = [key for key in REQUIRED_METRICS if not _finite(trial.get(key))]
            if missing:
                problems.append(f"{arm} trial {index}: no {', '.join(missing)}")
    return problems


def _stat(trials, key):
    return summarize([t.get(key, math.nan) for t in trials])


def _range_above(low_trials, high_trials, key):
    a, b = _stat(low_trials, key), _stat(high_trials, key)
    return a is not None and b is not None and b[1] > a[2]


def verdict(by_arm, low_arm, high_arm):
    """The pre-registered rule: "problem" or "no problem", and the reasons.

    Callers check `coverage_problems` first; missing measurements raise instead of passing.
    """
    lo, hi = by_arm[low_arm], by_arm[high_arm]
    if any(_stat(arm, key) is None for arm in (lo, hi) for key in ("main_p95_ms", "app_cpu_0_5")):
        raise ValueError(f"missing measurements for {low_arm} or {high_arm}")
    reasons = []
    p95 = _stat(hi, "main_p95_ms")
    if p95[0] > P95_LIMIT_MS and _range_above(lo, hi, "main_p95_ms"):
        reasons.append(f"(a) median main-thread p95 {p95[0]:.0f} ms > {P95_LIMIT_MS:.0f} ms, range above {low_arm}")
    cpu_lo, cpu_hi = _stat(lo, "app_cpu_0_5"), _stat(hi, "app_cpu_0_5")
    if cpu_hi[0] > 2 * cpu_lo[0] and cpu_hi[0] > CPU_LIMIT_PCT and _range_above(lo, hi, "app_cpu_0_5"):
        reasons.append(f"(b) median app CPU 0-5 s {cpu_hi[0]:.0f}% > 2x {cpu_lo[0]:.0f}% and > {CPU_LIMIT_PCT:.0f}%, "
                       f"range above {low_arm}")
    return ("problem" if reasons else "no problem"), reasons


def write_table(write, arms, trials):
    write("| Metric | " + " | ".join(arms) + " |")
    write("|---" * (len(arms) + 1) + "|")
    for key, label in METRICS:
        write(f"| {label} | " + " | ".join(fmt(_stat(trials[arm], key)) for arm in arms) + " |")
