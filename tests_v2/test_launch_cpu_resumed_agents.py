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
     - the CPU of the app's whole process tree (shells, agents, holder) over the same windows;
     - main-thread responsiveness: every 250 ms for the first 15 s, the round trip of
       `window.current`, the cheapest socket method that hops to the main thread. The socket's
       `system.ping` is answered off the main thread (contracts/v2/methods.json: off_main), so it
       cannot show a busy main thread; its round trip is recorded alongside for reference.
     - how many agents resumed within 30 s, and when each started.

Arms: N=0 (ten restored plain shells) and N=10 (ten resumed agents), alternated A, B, A, B for
--trials trials each (default 5), after one unrecorded warm-up launch. Each metric is reported as
the median and range over an arm's trials.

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
import json
import math
import os
from pathlib import Path
import plistlib
import shlex
import shutil
import signal
import socket
import statistics
import subprocess
import sys
import tempfile
import threading
import time
import uuid

_TESTS_V2_DIR = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, _TESTS_V2_DIR)
from test_idle_cpu import parse_ps_time  # noqa: E402

WINDOW_LAYOUT = (4, 4, 2)
TERMINALS = sum(WINDOW_LAYOUT)
CPU_WINDOWS = ((0.0, 5.0), (5.0, 15.0), (15.0, 30.0))
MEASURE_S = 30.0
SAMPLE_INTERVAL_S = 0.5
PROBE_WINDOW_S = 15.0
PROBE_INTERVAL_S = 0.25
PROBE_TIMEOUT_S = 15.0
STUB_BURN_CPU_S = 1.5
STUB_FRAME_S = 0.1
P95_LIMIT_MS = 200.0
CPU_LIMIT_PCT = 100.0
PROVIDERS = ("codex", "opencode")
ENV_DROP_PREFIXES = ("PROGRAMA_UI_TEST", "XCTest", "XCInject")
ENV_DROP_KEYS = (
    "PROGRAMA_SOCKET", "PROGRAMA_SOCKET_PATH", "PROGRAMA_SOCKET_PASSWORD", "PROGRAMA_DISABLE_SESSION_RESTORE",
    "PROGRAMA_SESSION_ESCROW_HOLDER_SOCKET", "DYLD_INSERT_LIBRARIES",
    "PROGRAMA_WORKSPACE_ID", "PROGRAMA_SURFACE_ID", "PROGRAMA_PANEL_ID", "PROGRAMA_TAB_ID",
)
# Preferences ride the NSUserDefaults argument domain (see test_scrollback_privacy_recovery.py):
# a plist in the isolated HOME is never read. `-key value` pairs do not suppress session restore.
LAUNCH_ARGUMENTS = (
    "-socketControlMode", "full",
    "-programaWelcomeShown", "YES",
    "-warnBeforeQuitShortcut", "NO",
    "-sessionAutoResumeAgents", "YES",
)

STUB = r'''#!{python}
# Synthetic agent written by tests_v2/test_launch_cpu_resumed_agents.py. Not a real agent: no
# network, no model, no Node runtime. A fixed {burn} s of CPU work stands in for a Node agent's
# startup; then it redraws a small full-screen frame every {frame} s, as a TUI spinner does.
import json, os, sys, time
markers = {markers!r}
started = time.time()
role = "seed" if "seed" in sys.argv[1:] else "resume"
marker = os.path.join(markers, role + "-" + str(os.getpid()) + ".json")
def record(**extra):
    data = dict(pid=os.getpid(), role=role, argv=sys.argv, name=os.path.basename(sys.argv[0]),
                started=started, **extra)
    with open(marker + ".tmp", "w") as fh:
        json.dump(data, fh)
    os.replace(marker + ".tmp", marker)
record()
cpu_start = time.process_time()
x = 1
while time.process_time() - cpu_start < {burn}:
    for _ in range(20000):
        x = (x * 1103515245 + 12345) & 0x7FFFFFFF
record(burned=time.time())
spinner = "|/-\\"
try:
    sys.stdout.write("\x1b[?1049h\x1b[?25l")
    n = 0
    while True:
        n += 1
        lines = ("stub agent " + os.path.basename(sys.argv[0]) + " (synthetic)",
                 spinner[n % 4] + " working, frame " + str(n),
                 "-" * 32,
                 "elapsed %6.1fs" % (time.time() - started))
        sys.stdout.write("\x1b[H" + "".join("\x1b[2K" + line + "\r\n" for line in lines))
        sys.stdout.flush()
        time.sleep({frame})
except OSError:
    pass
'''


class HarnessError(RuntimeError):
    """The scenario could not be set up, so the trial measured nothing."""


def require(condition, message):
    if not condition:
        raise HarnessError(message)


def eventually(description, operation, timeout=60.0, interval=0.2):
    deadline = time.monotonic() + timeout
    last = None
    while time.monotonic() < deadline:
        try:
            result = operation()
            if result:
                return result
        except (OSError, ValueError, KeyError, HarnessError) as error:
            last = error
        time.sleep(interval)
    raise HarnessError(f"Timed out: {description}" + (f" (last error: {last})" if last else ""))


def rpc(path, method, params=None, timeout=10.0):
    request_id = str(uuid.uuid4())
    with socket.socket(socket.AF_UNIX) as connection:
        connection.settimeout(timeout)
        connection.connect(str(path))
        connection.sendall(json.dumps({"id": request_id, "method": method, "params": params or {}}).encode() + b"\n")
        data = b""
        while b"\n" not in data:
            chunk = connection.recv(65536)
            require(bool(chunk), f"EOF from {method}")
            data += chunk
        response = json.loads(data.split(b"\n", 1)[0])
        require(response.get("id") == request_id and response.get("ok"),
                f"RPC failed: {method}: {json.dumps(response.get('error'))[:500]}")
        return response.get("result") or {}


class ProbeConnection:
    """One persistent socket for timed round trips; an error reply still counts as a round trip."""

    def __init__(self, path):
        self.sock = socket.socket(socket.AF_UNIX)
        self.sock.settimeout(PROBE_TIMEOUT_S)
        try:
            self.sock.connect(str(path))
        except OSError:
            self.sock.close()
            raise
        self.buffer = b""
        self.next_id = 1

    def round_trip_ms(self, method):
        request_id = self.next_id
        self.next_id += 1
        started = time.perf_counter()
        self.sock.sendall(json.dumps({"id": request_id, "method": method, "params": {}}).encode() + b"\n")
        while b"\n" not in self.buffer:
            chunk = self.sock.recv(65536)
            if not chunk:
                raise OSError("socket closed")
            self.buffer += chunk
        line, self.buffer = self.buffer.split(b"\n", 1)
        elapsed = (time.perf_counter() - started) * 1000.0
        if json.loads(line).get("id") != request_id:
            raise OSError("mismatched reply id")
        return elapsed

    def close(self):
        try:
            self.sock.close()
        except OSError:
            pass


def process_table():
    """pid -> (ppid, cpu seconds), from one `ps` call."""
    output = subprocess.run(["/bin/ps", "-axo", "pid=,ppid=,time="], capture_output=True, text=True).stdout
    table = {}
    for line in output.splitlines():
        parts = line.split()
        if len(parts) != 3:
            continue
        try:
            table[int(parts[0])] = (int(parts[1]), parse_ps_time(parts[2]))
        except ValueError:
            continue
    return table


def start_times():
    output = subprocess.run(["/bin/ps", "-axo", "pid=,lstart="], capture_output=True, text=True).stdout
    return {int(parts[0]): " ".join(parts[1:]) for line in output.splitlines() if len(parts := line.split()) >= 6}


def tree_pids(table, root_pid):
    children = {}
    for pid, (ppid, _) in table.items():
        children.setdefault(ppid, []).append(pid)
    seen, frontier = {root_pid}, [root_pid]
    while frontier:
        nxt = []
        for pid in frontier:
            for child in children.get(pid, []):
                if child not in seen:
                    seen.add(child)
                    nxt.append(child)
        frontier = nxt
    return seen if root_pid in table else set()


def percentile(values, fraction):
    ordered = sorted(values)
    if not ordered:
        return math.nan
    return ordered[max(0, math.ceil(fraction * len(ordered)) - 1)]


def installed_elsewhere(name):
    """True when `name` resolves on this job's PATH or in the paths macOS's path_helper puts first."""
    if shutil.which(name):
        return True
    dirs = []
    for source in [Path("/etc/paths")] + sorted(Path("/etc/paths.d").glob("*")):
        try:
            dirs += [line.strip() for line in source.read_text().splitlines() if line.strip()]
        except OSError:
            continue
    dirs += ["/opt/homebrew/bin", "/usr/local/bin", str(Path.home() / ".local/bin")]
    return any(os.access(os.path.join(d, name), os.X_OK) for d in dirs)


class Fixture:
    """One trial's isolated app: its own HOME, tag, control socket, stub and markers."""

    def __init__(self, executable, bundle, root, label, providers):
        self.executable = executable
        self.root = root / label
        self.root.mkdir(parents=True)
        self.tag = "ci-lcpu-" + uuid.uuid4().hex[:10]
        self.control = Path("/tmp") / f"programa-debug-{self.tag}.sock"
        self.holder_socket = Path(tempfile.gettempdir()) / f"{self.control.stem}-escrow-v2.sock"
        require(not self.control.exists() and not self.holder_socket.exists(), "Unique fixture socket already exists")
        home = self.root / "home"
        home.mkdir()
        self.snapshot_path = home / "Library/Application Support/programa" / f"session-{bundle}.json"
        self.markers = self.root / "markers"
        self.markers.mkdir()
        self.stub_dir = self.root / "bin"
        self.stub_dir.mkdir()
        self.work_dir = self.root / "work"
        self.work_dir.mkdir()
        python = sys.executable if sys.executable and " " not in sys.executable else "/usr/bin/env python3"
        stub = STUB.format(python=python, burn=STUB_BURN_CPU_S, frame=STUB_FRAME_S, markers=str(self.markers))
        for provider in providers:
            path = self.stub_dir / provider
            path.write_text(stub)
            path.chmod(0o755)
        self.environment = {key: value for key, value in os.environ.items()
                            if not key.startswith(ENV_DROP_PREFIXES) and key not in ENV_DROP_KEYS}
        self.environment.update(HOME=str(home), CFFIXED_USER_HOME=str(home), PROGRAMA_TAG=self.tag,
                                PATH=f"{self.stub_dir}:{os.environ.get('PATH', '/usr/bin:/bin')}")
        self.app = None
        self.owned = {}
        self.logs = []

    # Process ownership, as in test_restored_scrollback_survives_relaunch.py: only pids whose start
    # time still matches are signalled, so a recycled pid is never killed.
    def remember_descendants(self):
        if self.app is None or self.app.poll() is not None:
            return
        table, started = process_table(), start_times()
        for pid in tree_pids(table, self.app.pid):
            if pid in started:
                self.owned.setdefault(pid, started[pid])

    def kill_owned(self):
        started = start_times()
        for pid, stamp in list(self.owned.items()):
            if started.get(pid) == stamp:
                try:
                    os.kill(pid, signal.SIGKILL)
                except (ProcessLookupError, PermissionError):
                    pass
        self.owned.clear()
        holders = subprocess.run(["lsof", "-t", str(self.holder_socket)], capture_output=True, text=True).stdout.split()
        for pid in holders:
            if pid.isdigit() and int(pid) != os.getpid():
                try:
                    os.kill(int(pid), signal.SIGKILL)
                except (ProcessLookupError, PermissionError):
                    pass
        subprocess.run(["pkill", "-9", "-f", str(self.stub_dir)], capture_output=True)
        eventually("stub agents gone", lambda: subprocess.run(
            ["pgrep", "-f", str(self.stub_dir)], capture_output=True).returncode != 0, timeout=15)
        for path in (self.control, self.holder_socket):
            path.unlink(missing_ok=True)

    def launch(self):
        log_path = self.root / f"app-{len(self.logs)}.log"
        self.logs.append(log_path)
        with log_path.open("wb") as log:
            self.app = subprocess.Popen([str(self.executable), *LAUNCH_ARGUMENTS], env=self.environment,
                                        stdout=log, stderr=subprocess.STDOUT)
        return self.app

    def wait_ready(self):
        eventually("app control socket", lambda: self.control.exists() and rpc(self.control, "system.ping").get("pong"))
        require(self.app.poll() is None, "Launched app exited or delegated to another instance")

    def kill_app(self):
        self.remember_descendants()
        if self.app is not None and self.app.poll() is None:
            self.app.kill()
            self.app.wait(timeout=15)
        self.kill_owned()

    def app_log_tail(self):
        out = []
        for path in self.logs:
            try:
                out.append(f"--- {path.name} (tail) ---\n" + path.read_bytes()[-6000:].decode("utf-8", "replace"))
            except OSError:
                continue
        return "\n".join(out)

    def markers_of(self, role):
        found = []
        for path in self.markers.glob(f"{role}-*.json"):
            try:
                found.append(json.loads(path.read_text()))
            except (OSError, ValueError):
                continue
        return found

    def stub_command(self, provider, surface_id):
        return f"{shlex.quote(str(self.stub_dir / provider))} seed {surface_id}\n"


def build_layout(fixture):
    """Ten terminals over three windows, every pane visible. Returns (window, workspace, surface) rows."""
    control = fixture.control

    def first_window():
        rows = rpc(control, "window.list").get("windows", [])
        require(len(rows) == 1, f"Expected one window at first launch, found {len(rows)}")
        workspaces = rpc(control, "workspace.list", {"window_id": rows[0]["id"]}).get("workspaces", [])
        return rows[0]["id"] if len(workspaces) == 1 else None

    windows = [eventually("first window with one workspace", first_window, timeout=30)]
    for _ in WINDOW_LAYOUT[1:]:
        windows.append(rpc(control, "window.create")["window_id"])
    panes = []
    for window_id, count in zip(windows, WINDOW_LAYOUT):
        workspaces = rpc(control, "workspace.list", {"window_id": window_id}).get("workspaces", [])
        require(len(workspaces) == 1, f"Expected one workspace in window {window_id}, found {len(workspaces)}")
        workspace_id = workspaces[0]["id"]
        surfaces = [row["id"] for row in rpc(control, "surface.list", {"workspace_id": workspace_id}).get("surfaces", [])]
        require(len(surfaces) == 1, f"Expected one surface in workspace {workspace_id}, found {len(surfaces)}")
        # Balanced: split the first pane right, then each half down.
        queue, direction = list(surfaces), "right"
        while len(surfaces) < count:
            target = queue.pop(0)
            created = rpc(control, "surface.split", {"window_id": window_id, "workspace_id": workspace_id,
                                                     "surface_id": target, "direction": direction, "focus": False})
            surfaces.append(created["surface_id"])
            queue += [target, created["surface_id"]]
            direction = "down"
        panes += [(window_id, workspace_id, surface_id) for surface_id in surfaces]
    require(len(panes) == TERMINALS, f"Built {len(panes)} terminals, expected {TERMINALS}")
    return panes


def wait_for_prompts(fixture, panes):
    def started(row):
        _, workspace_id, surface_id = row
        result = rpc(fixture.control, "surface.read_text", {"workspace_id": workspace_id, "surface_id": surface_id})
        return bool((result.get("text") or result.get("base64") or "").strip())
    for row in panes:
        eventually(f"shell output in surface {row[2]}", lambda row=row: started(row), timeout=45)


def seed(fixture, agents, providers):
    """Seed launch: layout, agents running and reported, then a graceful quit. Returns the quit mode."""
    fixture.launch()
    fixture.wait_ready()
    panes = build_layout(fixture)
    wait_for_prompts(fixture, panes)
    reported = []
    for index, (window_id, workspace_id, surface_id) in enumerate(panes[:agents]):
        provider = providers[index % len(providers)]
        rpc(fixture.control, "surface.send_text", {"workspace_id": workspace_id, "surface_id": surface_id,
                                                   "text": fixture.stub_command(provider, surface_id), "force": True})
        reported.append((workspace_id, surface_id, provider))
    for workspace_id, surface_id, provider in reported:
        marker = eventually(f"seed stub running in {surface_id}", lambda sid=surface_id: next(
            (m for m in fixture.markers_of("seed") if sid in m["argv"]), None), timeout=45)
        rpc(fixture.control, "surface.report_agent_state", {
            "workspace_id": workspace_id, "surface_id": surface_id, "state": "working",
            "provider": provider, "session_id": str(uuid.uuid4()), "pid": marker["pid"],
        })
    for workspace_id, surface_id, _ in reported:
        def working(workspace_id=workspace_id, surface_id=surface_id):
            rows = rpc(fixture.control, "surface.list", {"workspace_id": workspace_id}).get("surfaces", [])
            return any(row["id"] == surface_id and row.get("agent_state") == "working" for row in rows)
        eventually(f"agent presence on {surface_id}", working, timeout=15)
    fixture.remember_descendants()

    mode = "graceful"
    try:
        rpc(fixture.control, "debug.shortcut.simulate", {"combo": "cmd+q"}, timeout=10)
    except (OSError, ValueError, HarnessError):
        pass  # The app may exit before it answers.
    try:
        fixture.app.wait(timeout=30)
    except subprocess.TimeoutExpired:
        # Fallback: the 8 s autosave carries the same agent fields; restore treats a crash the same.
        mode = "killed-after-autosave"
        eventually("agents in the autosaved session", lambda: saved_counts(fixture) == (TERMINALS, agents), timeout=40)
        fixture.app.kill()
        fixture.app.wait(timeout=15)
    terminals, resumable = saved_counts(fixture)
    require((terminals, resumable) == (TERMINALS, agents),
            f"Saved session has {terminals} terminals and {resumable} resumable agents, expected {TERMINALS} and {agents}")
    # No reattach: the next launch must fresh-spawn every pane, which is when resume runs.
    fixture.kill_owned()
    return mode


def saved_counts(fixture):
    snapshot = json.loads(fixture.snapshot_path.read_text())
    terminals = resumable = 0
    for window in snapshot.get("windows", []):
        for workspace in window.get("tabManager", {}).get("workspaces", []):
            for panel in workspace.get("panels", []):
                if panel.get("type") != "terminal":
                    continue
                terminals += 1
                if panel.get("agentWasRunning") is True and panel.get("agentResume"):
                    resumable += 1
    return terminals, resumable


def measure(fixture):
    """Relaunch (restore runs) and sample for MEASURE_S seconds from process start."""
    samples = [(0.0, {})]
    probes = []
    socket_ready = []
    stop = threading.Event()
    wall_start = time.time()
    t0 = time.monotonic()
    app = fixture.launch()

    def sampler():
        tick = 0
        while not stop.is_set():
            table = process_table()
            now = time.monotonic() - t0
            pids = tree_pids(table, app.pid)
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

    threads = [threading.Thread(target=sampler, daemon=True), threading.Thread(target=prober, daemon=True)]
    for thread in threads:
        thread.start()
    time.sleep(max(0.0, t0 + MEASURE_S + SAMPLE_INTERVAL_S - time.monotonic()))
    stop.set()
    for thread in threads:
        thread.join(timeout=PROBE_TIMEOUT_S + 5)
    require(app.poll() is None, f"App exited during the measurement (status {app.returncode})")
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
    metrics.update(main_samples=len(main),
                   main_p50_ms=percentile(main, 0.50), main_p95_ms=percentile(main, 0.95), main_max_ms=max(main, default=math.nan),
                   ping_p50_ms=percentile(ping, 0.50), ping_p95_ms=percentile(ping, 0.95), ping_max_ms=max(ping, default=math.nan))
    resumed = sorted(m["started"] - wall_start for m in fixture.markers_of("resume"))
    burned = sorted(m["burned"] - wall_start for m in fixture.markers_of("resume") if "burned" in m)
    metrics.update(resumed=len(resumed),
                   first_resume_s=resumed[0] if resumed else math.nan,
                   last_resume_s=resumed[-1] if resumed else math.nan,
                   last_burn_done_s=burned[-1] if burned else math.nan,
                   resume_starts_s=[round(t, 3) for t in resumed])
    return metrics


def run_trial(executable, bundle, root, label, agents, providers):
    fixture = Fixture(executable, bundle, root, label, providers)
    try:
        quit_mode = seed(fixture, agents, providers)
        samples, probes, socket_ready_s, wall_start = measure(fixture)
        app_pid = fixture.app.pid
        if agents:
            resumed = len(fixture.markers_of("resume"))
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
        reasons.append(f"(a) median main-thread p95 {p95[0]:.0f} ms > {P95_LIMIT_MS:.0f} ms, range above N={low_arm}")
    cpu_lo, cpu_hi = stat(lo, "app_cpu_0_5"), stat(hi, "app_cpu_0_5")
    if (cpu_lo is not None and cpu_hi is not None and cpu_hi[0] > 2 * cpu_lo[0]
            and cpu_hi[0] > CPU_LIMIT_PCT and above("app_cpu_0_5")):
        reasons.append(f"(b) median app CPU 0-5 s {cpu_hi[0]:.0f}% > 2x {cpu_lo[0]:.0f}% and > {CPU_LIMIT_PCT:.0f}%, "
                       f"range above N={low_arm}")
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
    arms = (0, args.agents)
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
                label = f"trial{index + 1}-n{arm}"
                while True:
                    print(f"== {label} ==", flush=True)
                    try:
                        result = run_trial(executable, bundle, root, label + f"-{retries}", arm, providers)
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

    decision, reasons = verdict(trials, arms[0], arms[1])
    write(f"### Launch CPU with resumed agents (Debug build, {machine_line()})")
    write("")
    write(f"{TERMINALS} terminals over {len(WINDOW_LAYOUT)} windows ({'+'.join(map(str, WINDOW_LAYOUT))} panes), "
          f"{args.trials} alternating trials per arm, median (range). Stub agents are synthetic "
          f"({STUB_BURN_CPU_S} s of CPU work, then a frame every {STUB_FRAME_S * 1000:.0f} ms; no network), "
          f"providers: {', '.join(providers)}. Quit modes: "
          + ", ".join(sorted({t['quit'] for arm in arms for t in trials[arm]})) + ".")
    write("")
    write(f"| Metric | N={arms[0]} | N={arms[1]} |")
    write("|---|---|---|")
    for key, label in METRICS:
        write(f"| {label} | {fmt(summarize([t[key] for t in trials[arms[0]]]))} | "
              f"{fmt(summarize([t[key] for t in trials[arms[1]]]))} |")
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
