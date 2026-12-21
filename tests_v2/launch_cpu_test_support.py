"""Fixture and process plumbing for test_launch_cpu_resumed_agents.py (INC-705).

An isolated app per trial (own HOME, tag, control socket, stub agent and markers), the socket
helpers it is driven with, and `ps`-based process accounting. CI only, like the test.
"""

from __future__ import annotations

import json
import os
from pathlib import Path
import shlex
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import time
import uuid

_TESTS_V2_DIR = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, _TESTS_V2_DIR)
from test_idle_cpu import parse_ps_time  # noqa: E402

WINDOW_LAYOUT = (4, 4, 2)
TERMINALS = sum(WINDOW_LAYOUT)
PROBE_TIMEOUT_S = 15.0
STUB_BURN_CPU_S = 1.5
STUB_FRAME_S = 0.1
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
    """pid -> (ppid, cpu seconds, tty), from one `ps` call."""
    output = subprocess.run(["/bin/ps", "-axo", "pid=,ppid=,time=,tty="], capture_output=True, text=True).stdout
    table = {}
    for line in output.splitlines():
        parts = line.split()
        if len(parts) != 4:
            continue
        try:
            table[int(parts[0])] = (int(parts[1]), parse_ps_time(parts[2]), parts[3])
        except ValueError:
            continue
    return table


def start_times():
    output = subprocess.run(["/bin/ps", "-axo", "pid=,lstart="], capture_output=True, text=True).stdout
    return {int(parts[0]): " ".join(parts[1:]) for line in output.splitlines() if len(parts := line.split()) >= 6}


def tree_pids(table, root_pid):
    children = {}
    for pid, (ppid, _, _) in table.items():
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


def tracked_pids(table, app_pid):
    """The app's process tree plus every process on a terminal and its descendants.

    The first run showed the panes' shells and agents are not in the app's ppid tree. On a CI
    runner nothing but Programa's panes owns a tty (this script runs without one), so a tty is
    what marks a pane's processes.
    """
    own = tree_pids(table, os.getpid())
    roots = [app_pid] + [pid for pid, (_, _, tty) in table.items() if tty not in ("??", "-") and pid not in own]
    tracked = set()
    for root in roots:
        tracked |= tree_pids(table, root)
    return tracked - own


def ancestry(pid):
    """"pid comm" from `pid` up to launchd, for the log: where a pane's processes hang."""
    output = subprocess.run(["/bin/ps", "-axo", "pid=,ppid=,tty=,comm="], capture_output=True, text=True).stdout
    rows = {}
    for line in output.splitlines():
        parts = line.split(None, 3)
        if len(parts) == 4 and parts[0].isdigit() and parts[1].isdigit():
            rows[int(parts[0])] = (int(parts[1]), parts[2], parts[3])
    chain = []
    while pid in rows and pid > 1 and len(chain) < 12:
        ppid, tty, comm = rows[pid]
        chain.append(f"{pid} {tty} {comm}")
        pid = ppid
    return " <- ".join(chain + [str(pid)])


def sample_main_thread(pid, seconds, out_path):
    """Run `sample` on the app and return the main thread's call graph, hot frames only."""
    subprocess.run(["/usr/bin/sample", str(pid), str(int(seconds)), "1", "-mayDie", "-file", str(out_path)],
                   capture_output=True, text=True, timeout=seconds + 60)
    try:
        lines = out_path.read_text(errors="replace").splitlines()
    except OSError as error:
        return f"<no sample output: {error}>"
    start = next((i for i, line in enumerate(lines) if "com.apple.main-thread" in line), None)
    if start is None:
        return "<main thread not found in sample output>"
    head = lines[start]
    indent = len(head) - len(head.lstrip())
    total = int(head.split()[0]) if head.split()[0].isdigit() else 0
    hot = [head]
    for line in lines[start + 1:]:
        stripped = line.lstrip()
        if not stripped or (len(line) - len(stripped) <= indent and "Thread_" in line):
            break
        count = stripped.lstrip("+!:| ").split(" ", 1)[0]
        if count.isdigit() and int(count) >= max(1, total // 20):
            hot.append(line[:220])
    return "\n".join(hot[:160])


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
