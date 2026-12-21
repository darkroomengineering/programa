#!/usr/bin/env python3
"""
Launch CPU with resumed agents (INC-705). CI only: it launches, quits and kills the app.

Question: with autoResumeAgents on, a fresh-spawned restored pane types its agent's resume line
(`codex resume <id>`, `opencode --session <id>`) at launch. Does resuming about ten agents at once
make the app's launch spike CPU or stall its main thread?

Scenario, per trial:
  1. Seed: launch the app with an isolated HOME and a unique tag, build ten terminals across three
     windows (4, 4 and 2 panes, so every pane is visible and starts at launch; Programa allows four
     panes per workspace, and a pane in a hidden workspace starts only when it is shown). In N of
     them, run the stub agent and report it over `surface.report_agent_state` with provider,
     session id and pid, the way the agent hooks do.
  2. Quit gracefully (Cmd+Q, the quit warning off) and check the saved session holds ten terminals
     and exactly N running, resumable agents.
  3. Kill the escrow holder and every process the seeding launch left, so the next launch cannot
     reattach a shell and must fresh-spawn every pane (the after-reboot path; a reattached pane
     keeps its agent running and resumes nothing).
  4. Relaunch and measure for 30 s from process start:
     - the app's own CPU over 0-5 s, 5-15 s and 15-30 s, from `ps -o time` deltas (% of one core);
     - the CPU of the app's process tree plus every process on a pane's terminal (shells and
       agents are not in the app's ppid tree) over the same windows;
     - main-thread responsiveness: every 250 ms for the first 15 s, the round trip of
       `window.current`, the cheapest socket method that hops to the main thread. The socket's
       `system.ping` is answered off the main thread (contracts/v2/methods.json: off_main), so it
       cannot show a busy main thread; its round trip is recorded alongside for reference.
     - how many agents resumed within 30 s, and when each started.

Diagnostics: after the measured trials, one extra trial per arm runs `sample` on the app over
1-11 s and logs the main thread's hot frames, to name what blocks it. Those trials are not counted.

Arms: N=0 (ten restored plain shells) and N=10 (ten resumed agents), the two the rule compares,
plus two explanatory arms the rule ignores: "N=10 quiet" (the agents resume, then do no work: the
app's own cost of resuming) and "N=10 deferred" (the agents hold their work until 15 s after
launch: what moving agent work past the restore would do). Arms run in a fixed rotation for
--trials rounds (default 5), after one unrecorded warm-up launch. Each metric is reported as the
median and range over an arm's trials.

Stub agent: synthetic. It stands in for a Node agent's startup with a fixed 1.5 s of CPU work
(CPU time, so under contention it takes longer to finish, as real work would), then redraws a
small full-screen frame every 100 ms, as a TUI spinner does. It makes no network calls and holds
almost no memory, so it cannot show a real agent's memory, network or disk cost. Codex launches
still go through Programa's bundled `codex` wrapper, which is real.

Decision rule, fixed before any number was measured:
  "problem" if, at N=10 compared with N=0, either
    (a) the median main-thread round trip p95 over the first 15 s exceeds 200 ms (Darkroom's
        interaction feedback limit), or
    (b) the app's own median CPU over 0-5 s is more than double N=0's and above 100% of one core;
  and in either case the N=10 range lies entirely above the N=0 range. A difference inside the
  ranges counts as no measurable difference. Otherwise "no problem".

Exit codes: 0 no problem, 1 problem, 2 harness error (the scenario could not be set up, so no
verdict). The CI job (nightly-extended-tests.yml, launch-cpu) runs only on workflow_dispatch.
"""

from __future__ import annotations

import argparse
import collections
import json
import math
import os
from pathlib import Path
import plistlib
import re
import statistics
import subprocess
import sys
import tempfile
import threading
import time

_TESTS_V2_DIR = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, _TESTS_V2_DIR)
from launch_cpu_test_support import (  # noqa: E402
    PROBE_TIMEOUT_S, STUB_BURN_CPU_S, STUB_DEFER_S, STUB_FRAME_S, TERMINALS, WINDOW_LAYOUT, Fixture, HarnessError,
    ProbeConnection, ancestry, installed_elsewhere, process_table, require, rpc, seed,
    tracked_pids,
)

CPU_WINDOWS = ((0.0, 5.0), (5.0, 15.0), (15.0, 30.0))
MEASURE_S = 30.0
SAMPLE_INTERVAL_S = 0.5
PROBE_WINDOW_S = 15.0
PROBE_INTERVAL_S = 0.25
P95_LIMIT_MS = 200.0
CPU_LIMIT_PCT = 100.0
PROVIDERS = ("codex", "opencode")
def percentile(values, fraction):
    ordered = sorted(values)
    if not ordered:
        return math.nan
    return ordered[max(0, math.ceil(fraction * len(ordered)) - 1)]


def named_app_frame(frame):
    """A Programa frame that says what runs: not the entry point, a thunk or an unsymbolized one."""
    return ("Programa DEV" in frame and "$main" not in frame and "entry_point" not in frame
            and not frame.startswith(("thunk for", "partial apply for thunk", "???")))


def sample_main_thread(pid, seconds, out_path):
    """Run `sample` on the app; return the main thread's samples by first Programa frame, and idle."""
    subprocess.run(["/usr/bin/sample", str(pid), str(int(seconds)), "1", "-mayDie", "-file", str(out_path)],
                   capture_output=True, text=True, timeout=seconds + 60)
    try:
        lines = out_path.read_text(errors="replace").splitlines()
    except OSError as error:
        return f"<no sample output: {error}>"
    start = next((i for i, line in enumerate(lines) if re.search(r"Thread_\d+.*(Main Thread|main-thread)", line)), None)
    if start is None:
        return "<main thread not found in sample output>"
    by_frame, idle, stack = collections.Counter(), 0, []
    for line in lines[start + 1:]:
        match = re.match(r"^([ +!:|]*)(\d+) (.*)$", line)
        if not match:
            continue
        depth, count, frame = len(match.group(1)), int(match.group(2)), match.group(3)
        if depth <= 4 and "Thread_" in frame:
            break
        while stack and stack[-1][0] >= depth:
            stack.pop()
        inside_app = any(named_app_frame(f) for _, f in stack)
        if named_app_frame(frame) and not inside_app:
            by_frame[re.sub(r"\s+\(in .*", "", frame)[:120]] += count
        if "mach_msg2_trap" in frame and not inside_app:
            idle += count
        stack.append((depth, frame))
    total = lines[start].split()[0]
    return "\n".join([f"main thread samples {total}, idle in the run loop {idle}"]
                     + [f"{count:6d} {frame}" for frame, count in by_frame.most_common(15)])


def measure(fixture, sample_path=None):
    """Relaunch (restore runs) and sample for MEASURE_S seconds from process start.

    With `sample_path`, also runs `sample` on the app over 1-11 s (a diagnostic trial: sampling
    suspends the app briefly, so its numbers are not used).
    """
    samples = [(0.0, {})]
    probes = []
    socket_ready = []
    stop = threading.Event()
    wall_start = time.time()
    t0 = time.monotonic()
    (fixture.markers / "launch.json").write_text(json.dumps({"wall": wall_start}))
    app = fixture.launch()

    def sampler():
        tick = 0
        while not stop.is_set():
            table = process_table()
            now = time.monotonic() - t0
            pids = tracked_pids(table, app.pid)
            samples.append((now, {pid: table[pid][1] for pid in pids}))
            tick += 1
            stop.wait(max(0.0, t0 + tick * SAMPLE_INTERVAL_S - time.monotonic()))

    def prober():
        connection = None
        tick = 0
        while not stop.is_set() and time.monotonic() - t0 < PROBE_WINDOW_S:
            if connection is None:
                try:
                    connection = ProbeConnection(fixture.control)
                    if not socket_ready:
                        socket_ready.append(time.monotonic() - t0)
                except OSError:
                    stop.wait(0.05)
                    continue
            try:
                at = time.monotonic() - t0
                ping_ms = connection.round_trip_ms("system.ping")
                main_ms = connection.round_trip_ms("window.current")
                probes.append((at, main_ms, ping_ms))
            except (OSError, ValueError):
                connection.close()
                connection = None
                continue
            tick = max(tick + 1, math.ceil((time.monotonic() - t0) / PROBE_INTERVAL_S))
            stop.wait(max(0.0, t0 + tick * PROBE_INTERVAL_S - time.monotonic()))
        if connection is not None:
            connection.close()

    stacks = []

    def stack_sampler():
        stop.wait(1.0)
        stacks.append(sample_main_thread(app.pid, 10, sample_path))

    threads = [threading.Thread(target=sampler, daemon=True), threading.Thread(target=prober, daemon=True)]
    if sample_path is not None:
        threads.append(threading.Thread(target=stack_sampler, daemon=True))
    for thread in threads:
        thread.start()
    time.sleep(max(0.0, t0 + MEASURE_S + SAMPLE_INTERVAL_S - time.monotonic()))
    stop.set()
    for thread in threads:
        thread.join(timeout=PROBE_TIMEOUT_S + 70)
    require(app.poll() is None, f"App exited during the measurement (status {app.returncode})")
    if stacks:
        print(f"--- main thread, hot frames over 1-11 s ({sample_path.name}) ---\n{stacks[0]}", flush=True)
    return samples, probes, (socket_ready[0] if socket_ready else math.nan), wall_start


def window_rate(samples, start, end, pids_of):
    """CPU % of one core over [start, end] between the samples that bracket it."""
    before = [s for s in samples if s[0] <= start]
    after = [s for s in samples if s[0] >= end]
    if not before or not after:
        return math.nan
    (t_a, cpu_a), (t_b, cpu_b) = before[-1], after[0]
    if t_b <= t_a:
        return math.nan
    total = 0.0
    for pid in pids_of(cpu_b):
        total += max(0.0, cpu_b[pid] - cpu_a.get(pid, 0.0))
    return total / (t_b - t_a) * 100.0


def trial_metrics(fixture, app_pid, agents, samples, probes, socket_ready_s, wall_start, quit_mode):
    metrics = {"agents": agents, "quit": quit_mode, "socket_ready_s": socket_ready_s}
    for start, end in CPU_WINDOWS:
        key = f"{int(start)}_{int(end)}"
        metrics[f"app_cpu_{key}"] = window_rate(samples, start, end, lambda cpu: [app_pid] if app_pid in cpu else [])
        metrics[f"tree_cpu_{key}"] = window_rate(samples, start, end, lambda cpu: list(cpu))
    main = [m for at, m, _ in probes if at <= PROBE_WINDOW_S]
    ping = [p for at, _, p in probes if at <= PROBE_WINDOW_S]
    metrics.update(main_samples=len(main), main_blocked_s=sum(m for m in main if m > 100.0) / 1000.0,
                   main_p50_ms=percentile(main, 0.50), main_p95_ms=percentile(main, 0.95), main_max_ms=max(main, default=math.nan),
                   ping_p50_ms=percentile(ping, 0.50), ping_p95_ms=percentile(ping, 0.95), ping_max_ms=max(ping, default=math.nan))
    # A stub run before this launch was started by the seeding launch itself, not by a resume.
    markers = fixture.markers_of("resume")
    early = [m for m in markers if m["started"] < wall_start]
    markers = [m for m in markers if m["started"] >= wall_start]
    resumed = sorted(m["started"] - wall_start for m in markers)
    burned = sorted(m["burned"] - wall_start for m in markers if "burned" in m)
    metrics["before_launch_argv"] = [m["argv"][1:] for m in early]
    metrics.update(resumed=len(resumed),
                   first_resume_s=resumed[0] if resumed else math.nan,
                   last_resume_s=resumed[-1] if resumed else math.nan,
                   last_burn_done_s=burned[-1] if burned else math.nan,
                   resume_starts_s=[round(t, 3) for t in resumed])
    return metrics


def run_trial(executable, bundle, root, label, agents, providers, mode="busy", sample_path=None):
    fixture = Fixture(executable, bundle, root, label, providers, mode)
    try:
        quit_mode = seed(fixture, agents, providers)
        samples, probes, socket_ready_s, wall_start = measure(fixture, sample_path)
        app_pid = fixture.app.pid
        resumed_markers = [m for m in fixture.markers_of("resume") if m["started"] >= wall_start]
        if resumed_markers:
            print(f"agent process chain: {ancestry(resumed_markers[0]['pid'])}", flush=True)
        if agents:
            resumed = len(resumed_markers)
            if resumed < agents:
                diagnostics = []
                try:
                    for row in rpc(fixture.control, "workspace.list").get("workspaces", [])[:1]:
                        for surface in rpc(fixture.control, "surface.list", {"workspace_id": row["id"]}).get("surfaces", [])[:1]:
                            text = rpc(fixture.control, "surface.read_text", {"workspace_id": row["id"], "surface_id": surface["id"]})
                            diagnostics.append(str(text.get("text") or text)[-1500:])
                except (OSError, ValueError, HarnessError) as error:
                    diagnostics.append(f"<no pane text: {error}>")
                raise HarnessError(f"Only {resumed} of {agents} agents resumed within {MEASURE_S:.0f} s; first pane:\n"
                                   + "\n".join(diagnostics))
        return trial_metrics(fixture, app_pid, agents, samples, probes, socket_ready_s, wall_start, quit_mode)
    except Exception:
        print(fixture.app_log_tail(), file=sys.stderr)
        raise
    finally:
        try:
            fixture.kill_app()
        except Exception as error:  # noqa: BLE001 - cleanup must not mask the trial's own result
            print(f"cleanup: {type(error).__name__}: {error}", file=sys.stderr)


def warm_up(executable, bundle, root, providers):
    fixture = Fixture(executable, bundle, root, "warmup", providers)
    try:
        fixture.launch()
        fixture.wait_ready()
    finally:
        fixture.kill_app()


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
    ("ping_p50_ms", "system.ping p50, off main (ms)"),
    ("ping_p95_ms", "system.ping p95, off main (ms)"),
    ("ping_max_ms", "system.ping max, off main (ms)"),
    ("socket_ready_s", "Socket accepting after launch (s)"),
    ("resumed", "Agents resumed within 30 s"),
    ("first_resume_s", "First agent start (s)"),
    ("last_resume_s", "Last agent start (s)"),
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


def verdict(by_arm, low_arm, high_arm):
    lo, hi = by_arm[low_arm], by_arm[high_arm]

    def stat(arm, key):
        return summarize([t[key] for t in arm])

    def above(key):
        a, b = stat(lo, key), stat(hi, key)
        return a is not None and b is not None and b[1] > a[2]

    reasons = []
    p95 = stat(hi, "main_p95_ms")
    if p95 is not None and p95[0] > P95_LIMIT_MS and above("main_p95_ms"):
        reasons.append(f"(a) median main-thread p95 {p95[0]:.0f} ms > {P95_LIMIT_MS:.0f} ms, range above {low_arm}")
    cpu_lo, cpu_hi = stat(lo, "app_cpu_0_5"), stat(hi, "app_cpu_0_5")
    if (cpu_lo is not None and cpu_hi is not None and cpu_hi[0] > 2 * cpu_lo[0]
            and cpu_hi[0] > CPU_LIMIT_PCT and above("app_cpu_0_5")):
        reasons.append(f"(b) median app CPU 0-5 s {cpu_hi[0]:.0f}% > 2x {cpu_lo[0]:.0f}% and > {CPU_LIMIT_PCT:.0f}%, "
                       f"range above {low_arm}")
    return ("problem" if reasons else "no problem"), reasons


def machine_line():
    def run(*command):
        return subprocess.run(command, capture_output=True, text=True).stdout.strip()
    memory = run("sysctl", "-n", "hw.memsize")
    memory_gb = f"{int(memory) // 2**30} GB" if memory.isdigit() else "unknown memory"
    return (f"{run('sysctl', '-n', 'hw.model')}, {run('sysctl', '-n', 'hw.ncpu')} CPUs, {memory_gb}, "
            f"macOS {run('sw_vers', '-productVersion')}")


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--app", required=True, type=Path)
    parser.add_argument("--trials", type=int, default=5)
    parser.add_argument("--agents", type=int, default=TERMINALS)
    parser.add_argument("--result-file", type=Path)
    parser.add_argument("--json-file", type=Path)
    args = parser.parse_args()
    if os.environ.get("CI") != "true":
        print("This measurement launches and kills the app; it runs only in CI", file=sys.stderr)
        return 2
    if not 0 < args.agents <= TERMINALS:
        print(f"--agents must be 1-{TERMINALS}", file=sys.stderr)
        return 2

    app = args.app.resolve()
    info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
    executable = app / "Contents/MacOS" / info["CFBundleExecutable"]
    bundle = info["CFBundleIdentifier"]
    providers = [name for name in PROVIDERS if not installed_elsewhere(name)]
    # The rule compares the first two arms. "quiet" (agents resume, then do nothing) and "deferred"
    # (agents hold their work until STUB_DEFER_S after launch) explain the result: the app's own
    # cost of resuming, and what moving agent work past the restore would do.
    busy = f"N={args.agents}"
    arm_specs = {"N=0": (0, "busy"), busy: (args.agents, "busy"),
                 f"{busy} quiet": (args.agents, "quiet"), f"{busy} deferred": (args.agents, "deferred")}
    arms = tuple(arm_specs)
    trials = {arm: [] for arm in arms}
    errors = []

    def write(text):
        print(text)
        if args.result_file:
            args.result_file.parent.mkdir(parents=True, exist_ok=True)
            with args.result_file.open("a", encoding="utf-8") as fh:
                fh.write(text + "\n")

    if not providers:
        write(f"LAUNCH_CPU_ERROR every stub provider ({', '.join(PROVIDERS)}) is installed on this runner, "
              "so a resume line would start a real agent")
        return 2

    with tempfile.TemporaryDirectory(prefix="programa-launch-cpu-") as temporary:
        root = Path(temporary)
        try:
            warm_up(executable, bundle, root, providers)
        except Exception as error:  # noqa: BLE001 - a failed setup is a harness error, never a verdict
            write(f"LAUNCH_CPU_ERROR warm-up launch failed: {type(error).__name__}: {error}")
            return 2
        retries = 2
        for index in range(args.trials):
            for arm in arms:
                label = f"trial{index + 1}-{arm.replace('=', '').replace(' ', '-')}"
                agents, mode = arm_specs[arm]
                while True:
                    print(f"== {label} ==", flush=True)
                    try:
                        result = run_trial(executable, bundle, root, label + f"-{retries}", agents, providers, mode)
                        print(json.dumps(result), flush=True)
                        trials[arm].append(result)
                        break
                    except Exception as error:  # noqa: BLE001 - a failed setup is a harness error, never a verdict
                        errors.append(f"{label}: {type(error).__name__}: {error}")
                        print(f"HARNESS ERROR {label}: {error}", file=sys.stderr, flush=True)
                        if retries == 0:
                            write(f"LAUNCH_CPU_ERROR {label}: {error}")
                            dump(args.json_file, arms, trials, errors, providers)
                            return 2
                        retries -= 1

        # Diagnostic trials, one per arm, with `sample` attached: they name what blocks the main
        # thread. Not counted, and their failure does not change the verdict.
        sample_dir = (args.json_file.parent if args.json_file else root) / "samples"
        sample_dir.mkdir(parents=True, exist_ok=True)
        for arm in arms[:2]:
            name = f"diagnostic-{arm.replace('=', '')}"
            print(f"== {name} ==", flush=True)
            try:
                run_trial(executable, bundle, root, name, arm_specs[arm][0], providers,
                          sample_path=sample_dir / f"sample-{arm.replace('=', '')}.txt")
            except Exception as error:  # noqa: BLE001 - diagnostics never change the verdict
                print(f"{name} failed: {type(error).__name__}: {error}", file=sys.stderr, flush=True)

    decision, reasons = verdict(trials, arms[0], arms[1])
    write(f"### Launch CPU with resumed agents (Debug build, {machine_line()})")
    write("")
    write(f"{TERMINALS} terminals over {len(WINDOW_LAYOUT)} windows ({'+'.join(map(str, WINDOW_LAYOUT))} panes), "
          f"{args.trials} alternating trials per arm, median (range). Stub agents are synthetic "
          f"({STUB_BURN_CPU_S} s of CPU work, then a frame every {STUB_FRAME_S * 1000:.0f} ms; no network; "
          f"quiet: no work; deferred: work from {STUB_DEFER_S:.0f} s after launch), "
          f"providers: {', '.join(providers)}. Quit modes: "
          + ", ".join(sorted({t['quit'] for arm in arms for t in trials[arm]})) + ".")
    write("")
    write("| Metric | " + " | ".join(arms) + " |")
    write("|---" * (len(arms) + 1) + "|")
    for key, label in METRICS:
        write(f"| {label} | " + " | ".join(fmt(summarize([t[key] for t in trials[arm]])) for arm in arms) + " |")
    write("")
    write(f"LAUNCH_CPU_VERDICT={decision.replace(' ', '_')}" + (": " + "; ".join(reasons) if reasons else ""))
    if errors:
        write(f"Retried trials: {'; '.join(e.splitlines()[0] for e in errors)}")
    dump(args.json_file, arms, trials, errors, providers)
    return 1 if decision == "problem" else 0


def dump(path, arms, trials, errors, providers):
    if not path:
        return
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps({
        "layout": WINDOW_LAYOUT, "arms": arms, "providers": providers, "errors": errors,
        "stub": {"burn_cpu_s": STUB_BURN_CPU_S, "frame_s": STUB_FRAME_S, "synthetic": True},
        "trials": {str(arm): trials[arm] for arm in arms},
    }, indent=2, default=str))


if __name__ == "__main__":
    raise SystemExit(main())
