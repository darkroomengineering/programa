#!/usr/bin/env python3
"""Behavioral contract for typed dispatch and lazy CLI socket acquisition."""

from __future__ import annotations

import errno
import json
import os
import socket
import subprocess
import tempfile
import threading
from pathlib import Path
from typing import Any
from unittest.mock import patch


CLI_PATH = os.environ.get("PROGRAMA_CLI_BIN", "")
WINDOW_ID = "11111111-1111-1111-1111-111111111111"
WORKSPACE_ID = "22222222-2222-2222-2222-222222222222"
SURFACE_ID = "33333333-3333-3333-3333-333333333333"
CHILD_WORKSPACE_ID = "55555555-5555-5555-5555-555555555555"
DESCENDANT_WORKSPACE_ID = "66666666-6666-6666-6666-666666666666"
HELPER_AGENT_ID = "77777777-7777-7777-7777-777777777777"
DESCENDANT_AGENT_ID = "88888888-8888-8888-8888-888888888888"
OTHER_HELPER_WORKSPACE_ID = "99999999-9999-9999-9999-999999999999"


class RecordedFrame(dict):
    """Keep exact parameters for assertions without printing login data on failure."""

    def __repr__(self) -> str:
        if self.get("method") == "auth.login":
            return "<auth.login redacted>"
        return super().__repr__()


class SocketRecorder:
    """Minimal v2 server that records whether and how the CLI used its socket."""

    def __init__(
        self,
        directory: str,
        *,
        workspace_items: list[dict[str, Any]] | None = None,
        agents_by_workspace: dict[str, list[dict[str, Any]]] | None = None,
        surface_items: list[dict[str, Any]] | None = None,
        listed_workspace_id: str | None = None,
        identify_caller: dict[str, Any] | None = None,
        required_password: str | None = None,
    ):
        self.path = os.path.join(directory, "programa.sock")
        self.accept_count = 0
        self.frames: list[dict[str, Any]] = []
        self.errors: list[str] = []
        self._stop = threading.Event()
        self._listener = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self._listener.bind(self.path)
        self._listener.listen(4)
        self._listener.settimeout(0.05)
        self._thread = threading.Thread(target=self._serve, daemon=True)
        self.workspace_items = workspace_items or [
            {"id": WORKSPACE_ID, "ref": "workspace:1", "selected": True}
        ]
        self.agents_by_workspace = agents_by_workspace or {}
        self.surface_items = surface_items
        self.listed_workspace_id = listed_workspace_id
        self.identify_caller = identify_caller
        self.required_password = required_password

    def __enter__(self) -> SocketRecorder:
        self._thread.start()
        return self

    def __exit__(self, exc_type, exc_value, traceback) -> None:
        self._stop.set()
        self._listener.close()
        self._thread.join(timeout=2.0)
        if self._thread.is_alive():
            self.errors.append("socket recorder thread did not stop")

    def _serve(self) -> None:
        while not self._stop.is_set():
            try:
                connection, _ = self._listener.accept()
            except socket.timeout:
                continue
            except OSError:
                return

            self.accept_count += 1
            try:
                self._serve_connection(connection)
            except Exception as exc:  # noqa: BLE001 - recorder must report, not hide, fixture failures
                self.errors.append(f"socket recorder failed: {exc}")
            finally:
                connection.close()

    def _serve_connection(self, connection: socket.socket) -> None:
        connection.settimeout(0.1)
        pending = b""
        authenticated = self.required_password is None
        while not self._stop.is_set():
            try:
                chunk = connection.recv(8192)
            except socket.timeout:
                continue
            if not chunk:
                return
            pending += chunk
            while b"\n" in pending:
                raw, pending = pending.split(b"\n", 1)
                if not raw:
                    continue
                request = RecordedFrame(json.loads(raw))
                self.frames.append(request)
                response = {
                    "id": request.get("id"),
                    "ok": True,
                    "result": self._result_for(request.get("method", ""), request.get("params", {})),
                }
                if self.required_password is not None:
                    if request.get("method") == "auth.login":
                        authenticated = request.get("params", {}).get("password") == self.required_password
                    if not authenticated:
                        response = {"id": request.get("id"), "ok": False,
                                    "error": {"code": "auth_failed", "message": "fixture authentication denied"}}
                connection.sendall(json.dumps(response, separators=(",", ":")).encode("utf-8") + b"\n")

    def _result_for(self, method: str, params: dict[str, Any]) -> dict[str, Any]:
        if method == "system.ping":
            return {"pong": True}
        if method == "window.list":
            return {"windows": [{"id": WINDOW_ID.upper(), "ref": "window:1", "key": False}]}
        if method == "workspace.list":
            return {"workspaces": self.workspace_items}
        if method == "agent.spawn":
            return {
                "agent_id": HELPER_AGENT_ID,
                "workspace_id": CHILD_WORKSPACE_ID,
                "surface_id": SURFACE_ID,
            }
        if method == "agent.task.list":
            agents = self.agents_by_workspace.get(str(params.get("workspace_id")), [])
            return {"agents": agents, "count": len(agents)}
        if method == "system.identify" and self.identify_caller is not None:
            return {"caller": self.identify_caller}
        if method == "surface.list":
            if self.surface_items is not None:
                listed: dict[str, Any] = {"surfaces": self.surface_items}
                if self.listed_workspace_id is not None:
                    listed["workspace_id"] = self.listed_workspace_id
                return listed
            return {
                "surfaces": [{
                    "id": SURFACE_ID,
                    "ref": "surface:1",
                    "workspace_id": params.get("workspace_id", WORKSPACE_ID),
                    "selected": True,
                }]
            }
        if method == "surface.move":
            return {
                "surface_id": params.get("surface_id", SURFACE_ID),
                "pane_id": "44444444-4444-4444-4444-444444444444",
                "workspace_id": params.get("workspace_id", WORKSPACE_ID),
                "window_id": params.get("window_id", WINDOW_ID),
            }
        return {}


class FramingRecorder(SocketRecorder):
    """Exercises the real CLI's response framing on a persistent connection."""

    def __init__(self, directory: str, mode: str):
        super().__init__(directory)
        self.mode = mode

    def _serve_connection(self, connection: socket.socket) -> None:
        connection.settimeout(0.1)
        pending = b""

        def request_line() -> dict[str, Any] | None:
            nonlocal pending
            while not self._stop.is_set():
                if b"\n" in pending:
                    line, pending = pending.split(b"\n", 1)
                    request = RecordedFrame(json.loads(line))
                    self.frames.append(request)
                    return request
                try:
                    chunk = connection.recv(8192)
                except socket.timeout:
                    continue
                if not chunk:
                    return None
                pending += chunk
            return None

        def response(request: dict[str, Any], result: dict[str, Any]) -> bytes:
            return json.dumps({"id": request.get("id"), "ok": True, "result": result},
                              separators=(",", ":")).encode("utf-8")

        def fragmented_send(payload: bytes) -> None:
            # Force separate writes, including a split inside an escaped newline.
            # The OS may coalesce reads; correctness must not depend on boundaries.
            split = payload.find(b"\\n")
            boundaries = sorted({1, len(payload) // 2, split + 1 if split >= 0 else 2, len(payload)})
            start = 0
            for end in boundaries:
                connection.sendall(payload[start:end])
                start = end
                if self._stop.wait(0.02):
                    return

        first = request_line()
        if first is None:
            return
        if self.mode == "authenticated-fragments":
            if first.get("method") != "auth.login" or first.get("params") != {"password": "framing-secret"}:
                self.errors.append(f"unexpected authentication request: {first!r}")
                return
            fragmented_send(response(first, {"authenticated": True}) + b"\n")
            request = request_line()
            if request is None:
                return
            fragmented_send(response(request, {"text": "first\nsecond"}) + b"\n")
            # Keep the server connection alive until the CLI closes it; a valid
            # frame must not require EOF, including after authentication.
            extra = request_line()
            if extra is not None:
                self.errors.append(f"unexpected extra request: {extra!r}")
        elif self.mode == "eof-before-newline":
            connection.sendall(response(first, {"text": "incomplete frame"}))
        elif self.mode == "whole-response-deadline":
            payload = response(first, {"text": "slow response"}) + b"\n"
            # Individual gaps remain below the one-second socket timeout, but
            # the complete response exceeds its budget. Partial data must not
            # renew that budget indefinitely.
            try:
                for start in range(0, len(payload), 5):
                    connection.sendall(payload[start:start + 5])
                    if self._stop.wait(0.2):
                        return
            except OSError as exc:
                # The client must close after its whole-response timeout. macOS
                # reports a close that races the send as ENOTCONN, not EPIPE.
                if exc.errno not in (errno.EPIPE, errno.ECONNRESET, errno.ENOTCONN):
                    raise
        else:
            connection.sendall(response(first, {"text": "valid frame"}) + b"\nunexpected trailing bytes")


def run_cli(
    socket_path: str,
    args: list[str],
    *,
    env_overrides: dict[str, str] | None = None,
    input_text: str | None = None,
) -> subprocess.CompletedProcess[str]:
    env = dict(os.environ)
    env.pop("PROGRAMA_SOCKET", None)
    env.pop("PROGRAMA_SOCKET_PATH", None)
    env.pop("PROGRAMA_SOCKET_PASSWORD", None)
    env.pop("PROGRAMA_WORKSPACE_ID", None)
    env.pop("PROGRAMA_SURFACE_ID", None)
    # Foundation resolves Application Support independently of the shell's HOME.
    with tempfile.TemporaryDirectory(prefix="pcli-home-") as home:
        env.update(HOME=home, CFFIXED_USER_HOME=home)
        if env_overrides:
            env.update(env_overrides)
        return subprocess.run(
            [CLI_PATH, "--socket", socket_path, *args],
            capture_output=True,
            text=True,
            input=input_text,
            check=False,
            timeout=8.0,
            env=env,
        )


def merged_output(process: subprocess.CompletedProcess[str]) -> str:
    return f"{process.stdout}\n{process.stderr}".strip()


def main() -> int:
    if not CLI_PATH or not Path(CLI_PATH).is_file() or not os.access(CLI_PATH, os.X_OK):
        print("FAIL: PROGRAMA_CLI_BIN must point to an executable programa CLI")
        return 1

    failures: list[str] = []

    def check(condition: bool, message: str) -> None:
        if not condition:
            failures.append(message)

    def expect_without_connection(
        name: str,
        args: list[str],
        *,
        expected_status: int | None = None,
        expect_failure: bool = False,
        output_contains: str | None = None,
    ) -> None:
        with tempfile.TemporaryDirectory(prefix="pcli-", dir="/tmp") as directory:
            with SocketRecorder(directory) as recorder:
                try:
                    process = run_cli(recorder.path, args)
                except subprocess.TimeoutExpired:
                    failures.append(f"{name}: CLI timed out")
                    return
            output = merged_output(process)
            check(not recorder.errors, f"{name}: recorder errors: {recorder.errors}")
            check(
                recorder.accept_count == 0,
                f"{name}: expected no socket connection, observed {recorder.accept_count}; output={output!r}",
            )
            if expected_status is not None:
                check(
                    process.returncode == expected_status,
                    f"{name}: exit={process.returncode}, want {expected_status}; output={output!r}",
                )
            if expect_failure:
                check(
                    process.returncode != 0,
                    f"{name}: unexpectedly exited 0; output={output!r}",
                )
            if output_contains is not None:
                check(
                    output_contains.lower() in output.lower(),
                    f"{name}: output missing {output_contains!r}: {output!r}",
                )

    # Connection/dispatch regressions: lookup and help must happen before any socket work.
    expect_without_connection("help command", ["help"], expected_status=0, output_contains="Usage:")
    expect_without_connection("mission help", ["mission", "--help"], expected_status=0, output_contains="mission.json")
    expect_without_connection("mission extra argument", ["mission", "unexpected"], expect_failure=True)
    with tempfile.TemporaryDirectory(prefix="pcli-", dir="/tmp") as directory:
        with SocketRecorder(directory) as recorder:
            snapshot = dict(version=1, phase="ready", total=5, completed=2, running=0,
                            ready=3, slots=2, recommended=2)
            for phase, counts, expected in [
                ("ready", dict(ready=3, recommended=2), "Recommended workers: 2"),
                ("running", dict(running=2), "2 running"),
                ("approval", {}, "Decide in Engine whether to approve this step. This report grants no access."),
                ("retry", {}, "In Engine, check what the failed step already did before retrying."),
                ("capacity", dict(ready=3, slots=0), "free worker slot"),
                ("blocked", {}, "Blocked. Check the run status in Engine to see why."),
                ("completed", dict(completed=5), "Mission complete"),
            ]:
                record = dict(snapshot, phase=phase, ready=0, recommended=0) | counts
                result = run_cli(recorder.path, ["mission"], input_text=json.dumps(record))
                check(result.returncode == 0 and expected in result.stdout, f"mission {phase}: {merged_output(result)}")
            result = run_cli(recorder.path, ["--json", "mission"], input_text=json.dumps(snapshot))
            check(result.returncode == 0 and json.loads(result.stdout) == snapshot, "mission JSON changed")
            for invalid in [
                "", "private-text", json.dumps(snapshot) + " " * 4096, "{}",
                *(json.dumps(snapshot | change) for change in [
                    dict(version=2), dict(phase="other"), dict(phase="approval"), dict(total=True),
                    dict(ready=4), dict(running=-1), dict(slots=101), dict(recommended=3),
                    dict(total=2**63 - 1, completed=2**63 - 1), dict(prompt="private-text"),
                    dict(phase="blocked", ready=0, recommended=0, running=3),
                    dict(phase="approval", recommended=0), dict(total=6, running=1),
                    dict(phase="retry", ready=0, recommended=0, running=1),
                    dict(phase="capacity", recommended=0, slots=2),
                ]),
            ]:
                result = run_cli(recorder.path, ["--json", "mission"], input_text=invalid)
                check(result.returncode != 0 and json.loads(result.stdout).get("ok") is False
                      and "private-text" not in merged_output(result), "mission accepted or echoed invalid input")
        check(recorder.accept_count == 0, "mission contacted the socket")
    expect_without_connection("mission status help", ["mission-status", "--help"],
                              expected_status=0, output_contains="engine.mission")
    ambient = {"PROGRAMA_WORKSPACE_ID": CHILD_WORKSPACE_ID}
    with tempfile.TemporaryDirectory(prefix="pcli-", dir="/tmp") as directory:
        with SocketRecorder(directory) as recorder:
            for args in [[], ["--workspace", " "], ["--workspace", "invalid"],
                         ["--workspace", "pane:1"], ["--workspace", "1"]]:
                result = run_cli(recorder.path, ["mission-status", *args],
                                 env_overrides=ambient, input_text=json.dumps(snapshot))
                check(result.returncode != 0, "mission-status accepted an implicit or invalid workspace")
            for invalid in ["", "private-text", json.dumps(snapshot | {"prompt": "private-text"}),
                            json.dumps(snapshot | {"recommended": 3}), json.dumps(snapshot) + " " * 4096]:
                result = run_cli(recorder.path, ["mission-status", "--workspace", "workspace:1"],
                                 env_overrides=ambient, input_text=invalid)
                check(result.returncode != 0 and "private-text" not in merged_output(result),
                      "mission-status accepted or echoed invalid input")
        check(not recorder.errors and not recorder.frames, "mission-status sent a request for invalid input or target")

    no_ready_stages = dict(ready=0, recommended=0)
    indicators = {
        "capacity": dict(icon="clock", color="#8E8E93"),
        "approval": dict(icon="hand.raised", color="#FF9500"),
        "retry": dict(icon="arrow.clockwise", color="#FF9500"),
        "blocked": dict(icon="exclamationmark.triangle", color="#FF3B30"),
    }
    for target, changes, expected in [
        (WORKSPACE_ID, {}, "2/5 · Recommended workers: 2"),
        (WORKSPACE_ID, dict(no_ready_stages, phase="running", running=1), "2/5 · 1 running"),
        (WORKSPACE_ID, dict(no_ready_stages, phase="blocked"), "2/5 · Blocked in Engine"),
        (WORKSPACE_ID, dict(no_ready_stages, phase="retry"), "2/5 · Review retry in Engine"),
        (WORKSPACE_ID, dict(no_ready_stages, phase="completed", completed=5), "5/5 · Mission complete"),
        ("workspace:1", dict(phase="capacity", slots=0, recommended=0), "2/5 · Waiting for a worker slot"),
        ("workspace:1", dict(no_ready_stages, phase="approval"), "2/5 · Approval needed in Engine"),
    ]:
        with tempfile.TemporaryDirectory(prefix="pcli-", dir="/tmp") as directory:
            with SocketRecorder(directory) as recorder:
                result = run_cli(recorder.path, ["mission-status", "--workspace", target],
                                 env_overrides=ambient, input_text=json.dumps(snapshot | changes))
            check(not recorder.errors and result.returncode == 0 and result.stdout.strip() == "OK",
                  f"mission-status failed for {expected}: {merged_output(result)}")
            methods = [frame.get("method") for frame in recorder.frames]
            lookups = ["window.list", "workspace.list"] if target == "workspace:1" else []
            check(methods == [*lookups, "workspace.set_status"], f"unexpected mission-status calls: {methods}")
            check(recorder.frames and recorder.frames[-1].get("params") == {
                "workspace_id": WORKSPACE_ID, "key": "engine.mission", "format": "plain", "value": expected,
            } | indicators.get(changes.get("phase"), {}),
                "mission-status must only update the named workspace's plain Engine entry")

    expect_without_connection("workspace-parent help", ["workspace-parent", "--help"],
                              expected_status=0, output_contains="--clear")
    with tempfile.TemporaryDirectory(prefix="pcli-", dir="/tmp") as directory:
        with SocketRecorder(directory) as recorder:
            for args in [[], ["--parent", WORKSPACE_ID], ["--clear"], ["--workspace", WORKSPACE_ID],
                         ["--workspace", WORKSPACE_ID, "--parent", " "],
                         ["--workspace", WORKSPACE_ID, "--parent", "pane:1"],
                         ["--workspace", "1", "--parent", WORKSPACE_ID],
                         ["--workspace", WORKSPACE_ID, "--parent", CHILD_WORKSPACE_ID, "--clear"]]:
                result = run_cli(recorder.path, ["workspace-parent", *args], env_overrides=ambient)
                check(result.returncode != 0, f"workspace-parent accepted {args}")
        check(not recorder.errors and not recorder.frames, "workspace-parent sent a request for an implicit or invalid workspace")
    for args, parent in [
        (["--workspace", "workspace:1", "--parent", CHILD_WORKSPACE_ID], CHILD_WORKSPACE_ID),
        (["--workspace", WORKSPACE_ID, "--clear"], None),
        (["--clear", "--workspace", WORKSPACE_ID], None),
    ]:
        with tempfile.TemporaryDirectory(prefix="pcli-", dir="/tmp") as directory:
            with SocketRecorder(directory) as recorder:
                result = run_cli(recorder.path, ["workspace-parent", *args], env_overrides=ambient)
            check(not recorder.errors and result.returncode == 0 and result.stdout.strip() == "OK",
                  f"workspace-parent {args} failed: {merged_output(result)}")
            check(recorder.frames and recorder.frames[-1].get("method") == "workspace.set_parent"
                  and recorder.frames[-1].get("params") == {"workspace_id": WORKSPACE_ID, "parent_workspace_id": parent},
                  f"workspace-parent {args} sent {recorder.frames}")

    expect_without_connection("codex help", ["codex", "--help"], expected_status=0, output_contains="Usage: programa codex")
    expect_without_connection(
        "claude provider rejects unknown action",
        ["claude", "bogus"],
        expect_failure=True,
        output_contains="Unknown claude subcommand",
    )
    expect_without_connection(
        "opencode provider rejects unknown action",
        ["opencode", "bogus"],
        expect_failure=True,
        output_contains="Unknown opencode subcommand",
    )
    expect_without_connection(
        "codex provider rejects unknown action",
        ["codex", "bogus"],
        expect_failure=True,
        output_contains="Unsupported codex subcommand",
    )
    expect_without_connection(
        "unknown command",
        ["definitely-not-a-command"],
        output_contains="Unknown command",
    )
    expect_without_connection(
        "unknown command help",
        ["definitely-not-a-command", "--help"],
        output_contains="Unknown command",
    )
    expect_without_connection(
        "unknown global option",
        ["--bogus", "ping"],
        output_contains="unknown",
    )

    # Unknown commands/options are usage failures, never successful no-ops.
    for name, args in [
        ("unknown command status", ["definitely-not-a-command"]),
        ("unknown command help status", ["definitely-not-a-command", "--help"]),
        ("unknown global option status", ["--bogus", "ping"]),
    ]:
        with tempfile.TemporaryDirectory(prefix="pcli-", dir="/tmp") as directory:
            with SocketRecorder(directory) as recorder:
                try:
                    process = run_cli(recorder.path, args)
                except subprocess.TimeoutExpired:
                    failures.append(f"{name}: CLI timed out")
                    continue
            check(process.returncode != 0, f"{name}: unexpectedly exited 0; output={merged_output(process)!r}")

    # Typed parsing regressions: invalid CLI values must fail before acquiring a client.
    expect_without_connection(
        "ping unexpected positional",
        ["ping", "unexpected"],
        output_contains="unexpected",
    )
    expect_without_connection(
        "non-finite progress",
        ["set-progress", "nan"],
        output_contains="progress",
    )
    expect_without_connection(
        "negative log limit",
        ["list-log", "--limit", "-1"],
        output_contains="limit",
    )
    expect_without_connection(
        "non-positive read lines",
        ["read-screen", "--lines", "0"],
        output_contains="lines",
    )
    expect_without_connection(
        "missing panel value",
        ["focus-panel", "--panel"],
        output_contains="panel",
    )

    # Representative coverage for every shared grammar shape in the exhaustive
    # registry: no-arg, required options, enums, typed flags, JSON, metadata,
    # tree flags, and nested local syntax must all fail before socket focus.
    for name, args, needle in [
        ("no-argument command rejects extras", ["capabilities", "extra"], "unexpected"),
        ("required option", ["focus-window"], "window"),
        ("direction enum", ["new-split", "diagonal"], "direction"),
        ("typed integer option", ["move-surface", "--surface", SURFACE_ID, "--index", "two"], "index"),
        ("typed boolean option", ["move-surface", "--surface", SURFACE_ID, "--focus", "maybe"], "focus"),
        ("window target cannot focus before validation", ["--window", WINDOW_ID, "move-surface", "--surface", SURFACE_ID, "--index", "two"], "index"),
        ("malformed rpc params", ["rpc", "system.ping", "[]"], "params"),
        ("focus state enum", ["set-app-focus", "sometimes"], "state"),
        ("unknown tree flag", ["tree", "--bogus"], "unknown"),
        ("markdown subcommand", ["markdown", "render", "README.md"], "subcommand"),
        ("metadata cardinality", ["set-status", "build"], "missing"),
    ]:
        expect_without_connection(
            name,
            args,
            expect_failure=True,
            output_contains=needle,
        )

    # Every malformed command above must return a usage failure.
    for name, args in [
        ("ping positional status", ["ping", "unexpected"]),
        ("progress status", ["set-progress", "nan"]),
        ("limit status", ["list-log", "--limit", "-1"]),
        ("lines status", ["read-screen", "--lines", "0"]),
        ("panel status", ["focus-panel", "--panel"]),
    ]:
        with tempfile.TemporaryDirectory(prefix="pcli-", dir="/tmp") as directory:
            with SocketRecorder(directory) as recorder:
                try:
                    process = run_cli(recorder.path, args)
                except subprocess.TimeoutExpired:
                    failures.append(f"{name}: CLI timed out")
                    continue
            check(process.returncode != 0, f"{name}: unexpectedly exited 0; output={merged_output(process)!r}")

    # Alias help remains available offline and points at the canonical grammar.
    for alias in ["rename-workspace", "rename-window"]:
        expect_without_connection(
            f"{alias} help",
            [alias, "--help"],
            expected_status=0,
            output_contains="Usage: programa rename-workspace",
        )

    # Outgoing values retain their CLI-side types after the registry refactor.
    with tempfile.TemporaryDirectory(prefix="pcli-", dir="/tmp") as directory:
        with SocketRecorder(directory) as recorder:
            progress = run_cli(
                recorder.path,
                ["set-progress", "0.5", "--label", "Build", "--workspace", WORKSPACE_ID],
            )
        check(progress.returncode == 0, f"typed progress command failed: {merged_output(progress)!r}")
        check(recorder.accept_count == 1, f"typed progress accepted {recorder.accept_count} connections, want 1")
        progress_frames = [frame for frame in recorder.frames if frame.get("method") == "workspace.set_progress"]
        check(len(progress_frames) == 1, f"typed progress frames={recorder.frames!r}")
        if progress_frames:
            params = progress_frames[0].get("params", {})
            check(type(params.get("value")) is float and params["value"] == 0.5, f"progress value lost float type: {params!r}")
            check(params.get("label") == "Build", f"progress label mismatch: {params!r}")
            check(params.get("workspace_id") == WORKSPACE_ID, f"progress workspace mismatch: {params!r}")

    with tempfile.TemporaryDirectory(prefix="pcli-", dir="/tmp") as directory:
        with SocketRecorder(directory) as recorder:
            move = run_cli(
                recorder.path,
                ["move-surface", "--surface", SURFACE_ID, "--index", "2", "--focus", "false"],
            )
        check(move.returncode == 0, f"typed move command failed: {merged_output(move)!r}")
        check(recorder.accept_count == 1, f"typed move accepted {recorder.accept_count} connections, want 1")
        move_frames = [frame for frame in recorder.frames if frame.get("method") == "surface.move"]
        check(len(move_frames) == 1, f"typed move frames={recorder.frames!r}")
        if move_frames:
            params = move_frames[0].get("params", {})
            check(type(params.get("index")) is int and params["index"] == 2, f"move index lost integer type: {params!r}")
            check(type(params.get("focus")) is bool and params["focus"] is False, f"move focus lost boolean type: {params!r}")

    # Claude Teams helpers use the native agent lifecycle instead of a second
    # workspace hierarchy maintained by the tmux shim.
    tmux_env = {
        "PROGRAMA_WORKSPACE_ID": WORKSPACE_ID,
        "PROGRAMA_SURFACE_ID": SURFACE_ID,
        "TMUX_PANE": "%1",
    }
    with tempfile.TemporaryDirectory(prefix="pcli-", dir="/tmp") as directory:
        with SocketRecorder(directory) as recorder:
            helper = run_cli(
                recorder.path,
                ["__tmux-compat", "new-window", "-n", "Reviewer", "-c", "/tmp", "printf", "ready"],
                env_overrides=tmux_env,
            )
    check(helper.returncode == 0, f"Claude Teams new-window failed: {merged_output(helper)!r}")
    spawn_frames = [frame for frame in recorder.frames if frame.get("method") == "agent.spawn"]
    check(len(spawn_frames) == 1, f"Claude Teams new-window frames={recorder.frames!r}")
    if spawn_frames:
        params = spawn_frames[0].get("params", {})
        check(params.get("parent_workspace_id") == WORKSPACE_ID, f"helper parent mismatch: {params!r}")
        check(params.get("host") == "claude-teams", f"helper host mismatch: {params!r}")
        check(params.get("task") == "Reviewer", f"helper task mismatch: {params!r}")
        check(params.get("initial_command") == "cd -- '/tmp' && printf ready\r", f"helper command mismatch: {params!r}")
        check("needs_isolation" not in params, f"helper unexpectedly requested isolation: {params!r}")
    check(
        not any(frame.get("method") in {"workspace.create", "surface.send_text"} for frame in recorder.frames),
        f"Claude Teams helper used legacy creation calls: {recorder.frames!r}",
    )

    with tempfile.TemporaryDirectory(prefix="pcli-", dir="/tmp") as directory:
        with SocketRecorder(directory) as recorder:
            split_helper = run_cli(
                recorder.path,
                ["__tmux-compat", "split-window", "-c", "/tmp", "echo", "split"],
                env_overrides=tmux_env,
            )
    check(split_helper.returncode == 0, f"Claude Teams split-window failed: {merged_output(split_helper)!r}")
    split_spawn_frames = [frame for frame in recorder.frames if frame.get("method") == "agent.spawn"]
    check(len(split_spawn_frames) == 1, f"Claude Teams split-window frames={recorder.frames!r}")
    if split_spawn_frames:
        params = split_spawn_frames[0].get("params", {})
        check(params.get("parent_workspace_id") == WORKSPACE_ID, f"split helper parent mismatch: {params!r}")
        check(params.get("host") == "claude-teams", f"split helper host mismatch: {params!r}")
        check(params.get("task") == "Helper", f"split helper task mismatch: {params!r}")
        check(params.get("initial_command") == "cd -- '/tmp' && echo split\r", f"split helper command mismatch: {params!r}")
    check(
        not any(frame.get("method") in {"workspace.create", "surface.send_text"} for frame in recorder.frames),
        f"Claude Teams split helper used legacy creation calls: {recorder.frames!r}",
    )

    workspace_items = [
        {"id": WORKSPACE_ID, "ref": "workspace:1", "selected": True},
        {
            "id": CHILD_WORKSPACE_ID,
            "ref": "workspace:2",
            "agent_parent_workspace_id": WORKSPACE_ID,
            "helpers": [{
                "id": HELPER_AGENT_ID,
                "host": "claude-teams",
                "workspace_id": CHILD_WORKSPACE_ID,
            }],
        },
        {
            "id": DESCENDANT_WORKSPACE_ID,
            "ref": "workspace:3",
            "agent_parent_workspace_id": CHILD_WORKSPACE_ID,
            "helpers": [{
                "id": DESCENDANT_AGENT_ID,
                "host": "claude-teams",
                "workspace_id": DESCENDANT_WORKSPACE_ID,
            }],
        },
        {
            "id": OTHER_HELPER_WORKSPACE_ID,
            "ref": "workspace:4",
            "agent_parent_workspace_id": WORKSPACE_ID,
            "helpers": [{
                "id": "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa",
                "host": "codex",
                "workspace_id": OTHER_HELPER_WORKSPACE_ID,
            }],
        },
    ]
    agents_by_workspace = {
        CHILD_WORKSPACE_ID: [{"id": HELPER_AGENT_ID}],
        DESCENDANT_WORKSPACE_ID: [{"id": DESCENDANT_AGENT_ID}],
    }
    with tempfile.TemporaryDirectory(prefix="pcli-", dir="/tmp") as directory:
        with SocketRecorder(
            directory,
            workspace_items=workspace_items,
            agents_by_workspace=agents_by_workspace,
        ) as recorder:
            killed = run_cli(
                recorder.path,
                ["__tmux-compat", "kill-window", "-t", WORKSPACE_ID],
                env_overrides=tmux_env,
            )
    check(killed.returncode == 0, f"Claude Teams root close failed: {merged_output(killed)!r}")
    close_frames = [frame for frame in recorder.frames if frame.get("method") == "workspace.close"]
    closed_ids = [frame.get("params", {}).get("workspace_id") for frame in close_frames]
    check(
        closed_ids == [DESCENDANT_WORKSPACE_ID, CHILD_WORKSPACE_ID, WORKSPACE_ID],
        f"Claude Teams close order changed: {recorder.frames!r}",
    )
    list_frames = [frame for frame in recorder.frames if frame.get("method") == "agent.task.list"]
    listed_workspace_ids = [frame.get("params", {}).get("workspace_id") for frame in list_frames]
    check(
        listed_workspace_ids == [DESCENDANT_WORKSPACE_ID, CHILD_WORKSPACE_ID],
        f"Claude Teams live-helper queries changed: {list_frames!r}",
    )
    check(
        all(frame.get("params", {}).get("include_finished") is False for frame in list_frames),
        f"Claude Teams queried finished helpers while closing: {list_frames!r}",
    )
    finished_ids = [
        frame.get("params", {}).get("agent_id")
        for frame in recorder.frames
        if frame.get("method") == "agent.task.finish"
    ]
    check(
        finished_ids == [DESCENDANT_AGENT_ID, HELPER_AGENT_ID],
        f"Claude Teams did not finish live helpers deepest-first: {recorder.frames!r}",
    )
    lifecycle_events = [
        (frame.get("method"), frame.get("params", {}).get("agent_id") or frame.get("params", {}).get("workspace_id"))
        for frame in recorder.frames
        if frame.get("method") in {"agent.task.finish", "workspace.close"}
    ]
    check(
        lifecycle_events == [
            ("agent.task.finish", DESCENDANT_AGENT_ID),
            ("workspace.close", DESCENDANT_WORKSPACE_ID),
            ("agent.task.finish", HELPER_AGENT_ID),
            ("workspace.close", CHILD_WORKSPACE_ID),
            ("workspace.close", WORKSPACE_ID),
        ],
        f"Claude Teams helper lifecycle order changed: {recorder.frames!r}",
    )

    # Global window targeting validates the window read-only, never focuses it,
    # and shares one lazy connection.
    with tempfile.TemporaryDirectory(prefix="pcli-", dir="/tmp") as directory:
        with SocketRecorder(directory) as recorder:
            ping = run_cli(recorder.path, ["--window", WINDOW_ID, "ping"])
        check(ping.returncode == 0, f"window-targeted ping failed: {merged_output(ping)!r}")
        check(recorder.accept_count == 1, f"window-targeted ping accepted {recorder.accept_count} connections, want 1")
        methods = [frame.get("method") for frame in recorder.frames]
        check(methods == ["window.list", "system.ping"], f"window-targeted ping frames changed: {methods!r}")
        check("window_id" not in recorder.frames[-1].get("params", {}),
              f"system.ping takes no window_id: {recorder.frames!r}")

    # A non-focus command scoped by --window routes window_id into its requests
    # instead of sending window.focus, which raises the window and activates the app.
    for args, method in [
        (["list-workspaces"], "workspace.list"),
        (["current-workspace"], "workspace.current"),
        (["new-workspace"], "workspace.create"),
        (["current-window"], "window.current"),
        (["tree"], "system.tree"),
    ]:
        for handle in (WINDOW_ID, "window:1"):
            with tempfile.TemporaryDirectory(prefix="pcli-window-", dir="/tmp") as directory:
                with SocketRecorder(directory) as recorder:
                    process = run_cli(recorder.path, ["--window", handle, *args], env_overrides={
                        "PROGRAMA_WORKSPACE_ID": WORKSPACE_ID, "PROGRAMA_SURFACE_ID": SURFACE_ID,
                    })
            name = f"--window {handle} {' '.join(args)}"
            check(process.returncode == 0, f"{name} failed: {merged_output(process)!r}")
            check(not recorder.errors, f"{name}: recorder errors: {recorder.errors}")
            check(not any(frame.get("method") == "window.focus" for frame in recorder.frames),
                  f"{name} focused the window: {recorder.frames!r}")
            requests = [frame for frame in recorder.frames if frame.get("method") == method]
            check(len(requests) == 1 and requests[0].get("params", {}).get("window_id") == handle,
                  f"{name} did not route {method} to the window: {recorder.frames!r}")

    # An explicit target in the request wins over the --window routing default.
    with tempfile.TemporaryDirectory(prefix="pcli-window-", dir="/tmp") as directory:
        with SocketRecorder(directory) as recorder:
            process = run_cli(recorder.path, ["--window", WINDOW_ID, "send", "--surface", SURFACE_ID, "hi"])
        sends = [frame for frame in recorder.frames if frame.get("method") == "surface.send_text"]
        check(process.returncode == 0, f"--window send failed: {merged_output(process)!r}")
        check(len(sends) == 1 and sends[0].get("params", {}).get("surface_id") == SURFACE_ID
              and "window_id" not in sends[0].get("params", {}),
              f"--window overrode an explicit surface target: {recorder.frames!r}")
        check(not any(frame.get("method") == "window.focus" for frame in recorder.frames),
              f"--window send focused the window: {recorder.frames!r}")

    # An unknown --window still fails loudly before the command runs.
    with tempfile.TemporaryDirectory(prefix="pcli-window-", dir="/tmp") as directory:
        with SocketRecorder(directory) as recorder:
            process = run_cli(recorder.path, ["--window", "window:9", "list-workspaces"])
        methods = [frame.get("method") for frame in recorder.frames]
        check(process.returncode != 0 and "not found" in merged_output(process).lower(),
              f"unknown --window did not fail: {merged_output(process)!r}")
        check(methods == ["window.list"], f"unknown --window ran the command or focused: {methods!r}")

    # --password-stdin authenticates with the first stdin line and keeps the
    # secret out of argv; it cannot be combined with --password.
    with tempfile.TemporaryDirectory(prefix="pcli-password-stdin-") as home:
        stdin_env = {"HOME": home, "CFFIXED_USER_HOME": home}
        with tempfile.TemporaryDirectory(prefix="pcli-", dir="/tmp") as directory:
            with SocketRecorder(directory) as recorder:
                process = run_cli(recorder.path, ["--password-stdin", "ping"],
                                  env_overrides=stdin_env, input_text="stdin-secret\nleftover\n")
            logins = [frame for frame in recorder.frames if frame.get("method") == "auth.login"]
            check(process.returncode == 0, f"--password-stdin ping failed: {merged_output(process)!r}")
            check(len(logins) == 1 and logins[0].get("params", {}).get("password") == "stdin-secret",
                  f"--password-stdin did not authenticate with the first stdin line: {recorder.frames!r}")
        for name, args, stdin in [
            ("--password-stdin empty", ["--password-stdin", "ping"], ""),
            ("--password with --password-stdin", ["--password", "argv-secret", "--password-stdin", "ping"], "stdin-secret\n"),
        ]:
            with tempfile.TemporaryDirectory(prefix="pcli-", dir="/tmp") as directory:
                with SocketRecorder(directory) as recorder:
                    process = run_cli(recorder.path, args, env_overrides=stdin_env, input_text=stdin)
            check(process.returncode != 0, f"{name}: unexpectedly exited 0; output={merged_output(process)!r}")
            check(recorder.accept_count == 0, f"{name}: connected before rejecting: {recorder.frames!r}")

    # Claude's native subagent hooks automatically create and finish one stable
    # virtual helper record in the sidebar helpers popover.
    subagent_payload = json.dumps({
        "session_id": "session-agent-overview",
        "agent_id": "agent-reviewer",
        "agent_type": "reviewer",
    })
    hook_env = {
        "PROGRAMA_WORKSPACE_ID": WORKSPACE_ID,
        "PROGRAMA_SURFACE_ID": SURFACE_ID,
        "PROGRAMA_CLAUDE_HOOK_STATE_PATH": "/tmp/programa-cli-registry-claude-hooks.json",
    }
    with tempfile.TemporaryDirectory(prefix="pcli-", dir="/tmp") as directory:
        hook_env["PROGRAMA_CLAUDE_HOOK_STATE_PATH"] = str(Path(directory) / "sessions.json")
        with SocketRecorder(directory) as recorder:
            started = run_cli(
                recorder.path,
                ["claude-hook", "subagent-start"],
                env_overrides=hook_env,
                input_text=subagent_payload,
            )
            stopped = run_cli(
                recorder.path,
                ["claude-hook", "subagent-stop"],
                env_overrides=hook_env,
                input_text=subagent_payload,
            )
            session_ended = run_cli(
                recorder.path,
                ["claude-hook", "session-end"],
                env_overrides=hook_env,
                input_text=subagent_payload,
            )
    check(started.returncode == 0, f"Claude subagent start hook failed: {merged_output(started)!r}")
    check(stopped.returncode == 0, f"Claude subagent stop hook failed: {merged_output(stopped)!r}")
    check(session_ended.returncode == 0, f"Claude session-end hook failed: {merged_output(session_ended)!r}")
    start_frames = [frame for frame in recorder.frames if frame.get("method") == "agent.task.start"]
    finish_frames = [frame for frame in recorder.frames if frame.get("method") == "agent.task.finish"]
    finish_session_frames = [frame for frame in recorder.frames if frame.get("method") == "agent.task.finish_session"]
    check(len(start_frames) == 1, f"Claude subagent start frames={recorder.frames!r}")
    check(len(finish_frames) == 1, f"Claude subagent finish frames={recorder.frames!r}")
    check(len(finish_session_frames) == 1, f"Claude session cleanup frames={recorder.frames!r}")
    if start_frames and finish_frames:
        start_params = start_frames[0].get("params", {})
        finish_params = finish_frames[0].get("params", {})
        check(start_params.get("agent_id") == finish_params.get("agent_id"), "Claude helper ID changed between hooks")
        check(start_params.get("placement") == "runs_with_parent", f"Claude helper placement={start_params!r}")
        check(start_params.get("task") == "reviewer", f"Claude helper title={start_params!r}")

    # A first hook invocation must persist its identity even before its state
    # directory exists, so session-end can clean up that same session.
    with tempfile.TemporaryDirectory(prefix="pcli-", dir="/tmp") as directory:
        state_path = Path(directory) / "missing" / "nested" / "sessions.json"
        lifecycle_env = dict(hook_env, PROGRAMA_CLAUDE_HOOK_STATE_PATH=str(state_path))
        payload = json.dumps({"session_id": "first-run-session"})
        with SocketRecorder(directory) as recorder:
            started = run_cli(recorder.path, ["claude-hook", "session-start"],
                              env_overrides=lifecycle_env, input_text=payload)
            check(started.returncode == 0, f"first hook failed: {merged_output(started)!r}")
            persisted = json.loads(state_path.read_text()) if state_path.exists() else {}
            session = persisted.get("sessions", {}).get("first-run-session", {})
            check(session.get("workspaceId") == WORKSPACE_ID and session.get("surfaceId") == SURFACE_ID,
                  f"first hook did not persist origin identity: {persisted!r}")
            ended = run_cli(recorder.path, ["claude-hook", "session-end"],
                            env_overrides=lifecycle_env, input_text=payload)
            check(ended.returncode == 0, f"session cleanup failed: {merged_output(ended)!r}")
            remaining = json.loads(state_path.read_text()) if state_path.exists() else None
            check(remaining is not None and "first-run-session" not in remaining.get("sessions", {}),
                  f"session cleanup did not persist removal: {remaining!r}")

    # Agent hooks fail open: with programa unreachable they ack like a handled event
    # and exit 0, so a quit or restarting app never blocks the agent.
    with tempfile.TemporaryDirectory(prefix="pcli-", dir="/tmp") as directory:
        dead_socket = os.path.join(directory, "missing.sock")
        for hook_command, ack in (("claude-hook", "OK"), ("codex-hook", "{}"), ("opencode-hook", "{}")):
            dead = run_cli(
                dead_socket,
                [hook_command, "notification"],
                env_overrides=dict(hook_env, PROGRAMA_CLAUDE_HOOK_STATE_PATH=str(Path(directory) / "sessions.json")),
                input_text=json.dumps({"session_id": "dead-socket-session"}),
            )
            check(dead.returncode == 0, f"{hook_command} failed on a dead socket: {merged_output(dead)!r}")
            check(dead.stdout.strip() == ack, f"{hook_command} dead-socket stdout={dead.stdout!r}, want {ack!r}")
            check(dead.stderr.strip() == "", f"{hook_command} dead-socket stderr={dead.stderr!r}")

    # A corrupt session store is never rewritten by a lookup, and a write moves it
    # aside instead of silently wiping it.
    with tempfile.TemporaryDirectory(prefix="pcli-", dir="/tmp") as directory:
        state_path = Path(directory) / "sessions.json"
        corrupt_path = Path(str(state_path) + ".corrupt")
        corrupt_env = dict(hook_env, PROGRAMA_CLAUDE_HOOK_STATE_PATH=str(state_path))
        payload = json.dumps({"session_id": "corrupt-store-session"})
        state_path.write_text("{not json", encoding="utf-8")
        with SocketRecorder(directory) as recorder:
            looked_up = run_cli(recorder.path, ["claude-hook", "prompt-submit"],
                                env_overrides=corrupt_env, input_text=payload)
            check(looked_up.returncode == 0, f"lookup on corrupt store failed: {merged_output(looked_up)!r}")
            check(state_path.read_text(encoding="utf-8") == "{not json" and not corrupt_path.exists(),
                  "a session lookup rewrote or quarantined the corrupt store")
            started = run_cli(recorder.path, ["claude-hook", "session-start"],
                              env_overrides=corrupt_env, input_text=payload)
            check(started.returncode == 0, f"write on corrupt store failed: {merged_output(started)!r}")
        check(corrupt_path.exists() and corrupt_path.read_text(encoding="utf-8") == "{not json",
              "a write did not move the corrupt store aside")
        check("corrupt-store-session" in json.loads(state_path.read_text(encoding="utf-8")).get("sessions", {}),
              "a write on a corrupt store did not start a fresh store")

    # Claude Code reports an AskUserQuestion dialog with the same Notification payload as
    # a tool-approval dialog, so the question saved at PreToolUse must label it until
    # Claude resumes, and never a later real permission prompt.
    permission_payload = {"message": "Claude needs your permission", "notification_type": "permission_prompt"}
    question_text = "Which discount types should the checkout support?"
    question_payload = {
        "tool_name": "AskUserQuestion",
        "tool_input": {"questions": [{
            "question": question_text,
            "header": "Discounts",
            "multiSelect": True,
            "options": [{"label": "Percentage"}, {"label": "Fixed amount"}],
        }]},
    }
    with tempfile.TemporaryDirectory(prefix="pcli-", dir="/tmp") as directory:
        question_env = dict(hook_env, PROGRAMA_CLAUDE_HOOK_STATE_PATH=str(Path(directory) / "sessions.json"))
        with SocketRecorder(directory) as recorder:
            def claude_hook(event: str, session_id: str, extra: dict[str, Any] | None = None) -> None:
                payload = json.dumps({"session_id": session_id, **(extra or {})})
                ran = run_cli(recorder.path, ["claude-hook", event], env_overrides=question_env, input_text=payload)
                check(ran.returncode == 0, f"claude-hook {event} failed: {merged_output(ran)!r}")

            def needs_input_after(event_steps: list[tuple[str, dict[str, Any] | None]], session_id: str) -> dict[str, Any]:
                for event, extra in event_steps:
                    claude_hook(event, session_id, extra)
                before = len(recorder.frames)
                claude_hook("notification", session_id, permission_payload)
                frames = [f for f in recorder.frames[before:] if f.get("method") == "agent.needs_input"]
                check(len(frames) == 1, f"{session_id}: want one agent.needs_input, frames={recorder.frames[before:]!r}")
                return frames[0].get("params", {}) if frames else {}

            asked = needs_input_after([("session-start", None), ("pre-tool-use", question_payload)], "question-session")
            check(asked.get("kind") == "question" and asked.get("subtitle") == "Waiting",
                  f"AskUserQuestion notification read as {asked!r}, want a Waiting question")
            check(question_text in str(asked.get("body")), f"AskUserQuestion body={asked.get('body')!r}")

            after_tool = needs_input_after([("pre-tool-use", {"tool_name": "Bash", "tool_input": {"command": "ls"}})],
                                           "question-session")
            check(after_tool.get("kind") == "permission" and after_tool.get("subtitle") == "Permission",
                  f"permission prompt after an answered question read as {after_tool!r}")

            after_prompt = needs_input_after([("pre-tool-use", question_payload), ("prompt-submit", None)],
                                             "question-session")
            check(after_prompt.get("kind") == "permission",
                  f"permission prompt after a new user prompt read as {after_prompt!r}")

            after_idle = needs_input_after([
                ("session-start", None),
                ("notification", {"message": "Claude is waiting for your input", "notification_type": "idle_prompt"}),
                ("prompt-submit", None),
            ], "idle-session")
            check(after_idle.get("kind") == "permission",
                  f"permission prompt after an idle prompt read as {after_idle!r}")

    # The implicit password file is security-sensitive: only a regular,
    # user-owned, private file may contribute an auth frame.
    def password_file_frames(kind: str) -> tuple[subprocess.CompletedProcess[str], list[dict[str, Any]]]:
        with tempfile.TemporaryDirectory(prefix=f"programa-cli-password-{kind}-") as home:
            password_dir = Path(home) / "Library" / "Application Support" / "programa"
            password_dir.mkdir(parents=True, mode=0o700)
            password_path = password_dir / "socket-control-password"
            if kind == "symlink":
                target = Path(home) / "password-target"
                target.write_text("file-secret\n", encoding="utf-8")
                target.chmod(0o600)
                password_path.symlink_to(target)
            else:
                password_path.write_text("file-secret\n", encoding="utf-8")
                password_path.chmod(0o600 if kind in {"secure", "ambient"} else 0o644)

            fixture_home = {"HOME": home, "CFFIXED_USER_HOME": home}
            with tempfile.TemporaryDirectory(prefix="pcli-", dir="/tmp") as socket_directory:
                with SocketRecorder(socket_directory) as recorder:
                    if kind == "ambient":
                        with patch.dict(os.environ, fixture_home):
                            process = run_cli(recorder.path, ["ping"])
                    else:
                        process = run_cli(recorder.path, ["ping"], env_overrides=fixture_home)
            return process, recorder.frames

    ambient_process, ambient_frames = password_file_frames("ambient")
    check(ambient_process.returncode == 0 and [f.get("method") for f in ambient_frames] == ["system.ping"],
          "registry inherited a socket login from the parent home")
    secure_process, secure_frames = password_file_frames("secure")
    check(secure_process.returncode == 0, f"secure password file ping failed: {merged_output(secure_process)!r}")
    secure_auth = [frame for frame in secure_frames if frame.get("method") == "auth.login"]
    check(
        len(secure_auth) == 1 and secure_auth[0].get("params", {}).get("password") == "file-secret",
        f"secure password file was not used exactly once: {secure_frames!r}",
    )

    check("file-secret" not in repr(secure_frames), "registry diagnostics exposed a synthetic login")

    for kind in ["permissive", "symlink"]:
        process, frames = password_file_frames(kind)
        check(process.returncode == 0, f"{kind} password file ping failed: {merged_output(process)!r}")
        check(
            all(frame.get("method") != "auth.login" for frame in frames),
            f"{kind} password file was trusted: {frames!r}",
        )

    # A shell's origin remains its target even after the user focuses another pane.
    other_surface = "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"
    origin_surfaces = [
        {"id": SURFACE_ID, "ref": "surface:1", "workspace_id": WORKSPACE_ID, "selected": False, "focused": False},
        {"id": other_surface, "ref": "surface:2", "workspace_id": WORKSPACE_ID, "selected": True, "focused": True},
    ]
    for args, method in [
        (["close-surface"], "surface.close"),
        (["send", "origin text"], "surface.send_text"),
        (["send-key", "enter"], "surface.send_key"),
        (["read-screen"], "surface.read_text"),
        (["wait-surface", "--pattern", "ready"], "surface.wait"),
        (["new-split", "right"], "surface.split"),
    ]:
        for explicit in (False, True):
            with tempfile.TemporaryDirectory(prefix="pcli-origin-", dir="/tmp") as directory:
                with SocketRecorder(directory, surface_items=origin_surfaces) as recorder:
                    invocation = args + (["--surface", other_surface] if explicit else [])
                    process = run_cli(recorder.path, invocation, env_overrides={
                        "PROGRAMA_WORKSPACE_ID": WORKSPACE_ID, "PROGRAMA_SURFACE_ID": SURFACE_ID,
                    })
                requests = [frame for frame in recorder.frames if frame.get("method") == method]
                check(len(requests) == 1, f"{invocation}: missing target operation: {recorder.frames!r}; {merged_output(process)}")
                if requests:
                    check(requests[0].get("params", {}).get("surface_id") == (other_surface if explicit else SURFACE_ID),
                          f"{invocation}: operation escaped caller origin: {requests!r}")
                check(not any(frame.get("method") in ("surface.focus", "pane.focus", "workspace.select", "window.focus")
                              for frame in recorder.frames), f"{invocation}: changed focus: {recorder.frames!r}")
                check(not recorder.errors, f"origin fixture: {recorder.errors}")

    # A globally unique origin needs no selected-workspace membership lookup
    # when the shell supplied no workspace scope.
    with tempfile.TemporaryDirectory(prefix="pcli-global-origin-", dir="/tmp") as directory:
        with SocketRecorder(directory, surface_items=[origin_surfaces[1]]) as recorder:
            process = run_cli(recorder.path, ["close-surface"], env_overrides={
                "PROGRAMA_SURFACE_ID": SURFACE_ID,
            })
        closes = [frame for frame in recorder.frames if frame.get("method") == "surface.close"]
        check(process.returncode == 0, f"global origin close failed: {merged_output(process)}")
        check(len(closes) == 1 and closes[0].get("params", {}).get("surface_id") == SURFACE_ID,
              f"global origin was redirected through selected workspace: {recorder.frames!r}")
        check(not any(frame.get("method") in ("surface.focus", "pane.focus", "workspace.select", "window.focus")
                      for frame in recorder.frames), f"global origin changed focus: {recorder.frames!r}")
        check(not recorder.errors, f"global origin fixture: {recorder.errors}")

    # A shell reattached after a relaunch keeps its spawn-time ids, which the
    # listing no longer contains; the server resolves them to the restored pane.
    restored_surface = "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb"
    restored_workspace = "cccccccc-cccc-cccc-cccc-cccccccccccc"
    reattached_cases = [
        ("aliased surface", None, restored_surface, restored_surface,
         {"workspace_id": WORKSPACE_ID, "surface_id": restored_surface}),
        ("aliased workspace", restored_workspace, restored_surface, restored_surface,
         {"workspace_id": restored_workspace, "surface_id": restored_surface}),
        ("gone origin", None, restored_surface, None,
         {"workspace_id": WORKSPACE_ID, "surface_id": None}),
    ]
    for name, listed_workspace, listed_surface, expected_surface, caller in reattached_cases:
        surfaces = [
            {"id": listed_surface, "ref": "surface:1", "selected": False, "focused": False},
            {"id": other_surface, "ref": "surface:2", "selected": True, "focused": True},
        ]
        with tempfile.TemporaryDirectory(prefix="pcli-reattached-", dir="/tmp") as directory:
            with SocketRecorder(directory, surface_items=surfaces, listed_workspace_id=listed_workspace,
                                identify_caller=caller) as recorder:
                process = run_cli(recorder.path, ["send", "origin text"], env_overrides={
                    "PROGRAMA_WORKSPACE_ID": WORKSPACE_ID, "PROGRAMA_SURFACE_ID": SURFACE_ID,
                })
        check(process.returncode == 0, f"{name}: send failed: {merged_output(process)}")
        identifies = [frame for frame in recorder.frames if frame.get("method") == "system.identify"]
        check(len(identifies) == 1 and identifies[0].get("params", {}).get("caller")
              == {"workspace_id": WORKSPACE_ID, "surface_id": SURFACE_ID},
              f"{name}: origin ids were not sent for server resolution: {recorder.frames!r}")
        sends = [frame for frame in recorder.frames if frame.get("method") == "surface.send_text"]
        check(len(sends) == 1, f"{name}: missing send: {recorder.frames!r}")
        if sends:
            check(sends[0].get("params", {}).get("surface_id") == expected_surface,
                  f"{name}: send targeted the wrong surface: {sends!r}")
        check(not any(frame.get("method") in ("surface.focus", "pane.focus", "workspace.select", "window.focus")
                      for frame in recorder.frames), f"{name}: changed focus: {recorder.frames!r}")
        check(not recorder.errors, f"{name} fixture: {recorder.errors}")

    # Malformed membership data cannot establish that a short-ref origin is
    # absent: falling back here could close a different, focused terminal.
    for reference in (None, 7):
        malformed_surface = {"id": SURFACE_ID, "workspace_id": WORKSPACE_ID}
        if reference is not None:
            malformed_surface["ref"] = reference
        with tempfile.TemporaryDirectory(prefix="pcli-malformed-origin-", dir="/tmp") as directory:
            with SocketRecorder(directory, surface_items=[malformed_surface]) as recorder:
                process = run_cli(recorder.path, ["close-surface"], env_overrides={
                    "PROGRAMA_WORKSPACE_ID": WORKSPACE_ID,
                    "PROGRAMA_SURFACE_ID": "surface:1",
                })
            methods = [frame.get("method") for frame in recorder.frames]
            check(process.returncode != 0, f"malformed membership was accepted: {recorder.frames!r}")
            check("surface.list" in methods, f"short origin membership was not checked: {recorder.frames!r}")
            check(not any(method in ("surface.close", "surface.focus", "pane.focus", "workspace.select", "window.focus")
                          for method in methods), f"malformed membership caused a destructive/focus operation: {recorder.frames!r}")
            check(not recorder.errors, f"malformed membership fixture: {recorder.errors}")

    for password in ("accepted-secret", "wrong-secret"):
        with tempfile.TemporaryDirectory(prefix="pcli-open-auth-", dir="/tmp") as directory:
            document = Path(directory) / "document.txt"
            document.write_text("open me", encoding="utf-8")
            with SocketRecorder(directory, required_password="accepted-secret") as recorder:
                process = run_cli(recorder.path, ["--password", password, str(document)])
            methods = [frame.get("method") for frame in recorder.frames]
            expected = ["auth.login", "workspace.create"] if password == "accepted-secret" else ["auth.login"]
            check(methods == expected, f"file open authentication ordering: {methods!r}, expected {expected!r}")
            check(recorder.accept_count == 1, f"file open retried connection after authentication: {recorder.accept_count}")
            if password == "wrong-secret":
                check(process.returncode != 0, "denied file open reported success")
            check(not recorder.errors, f"file open fixture: {recorder.errors}")

    for mode in ("authenticated-fragments", "eof-before-newline", "trailing-bytes", "whole-response-deadline"):
        with tempfile.TemporaryDirectory(prefix="pcli-framing-", dir="/tmp") as directory:
            with FramingRecorder(directory, mode) as recorder:
                args = ["--json"]
                if mode == "authenticated-fragments":
                    args += ["--password", "framing-secret"]
                args += ["rpc", "surface.read_text", json.dumps({"surface_id": SURFACE_ID})]
                process = run_cli(recorder.path, args, env_overrides={"PROGRAMA_CLI_RESPONSE_TIMEOUT_SEC": "1"})
            expected_methods = (["auth.login"] if mode == "authenticated-fragments" else []) + ["surface.read_text"]
            check([frame.get("method") for frame in recorder.frames] == expected_methods,
                  f"{mode}: wrong request sequence: {recorder.frames!r}")
            check(recorder.accept_count == 1, f"{mode}: did not preserve the connection")
            if recorder.frames:
                check(recorder.frames[-1].get("params") == {"surface_id": SURFACE_ID},
                      f"{mode}: RPC parameters changed: {recorder.frames!r}")
            check(not recorder.errors, f"{mode}: fixture errors: {recorder.errors}")
            if mode == "authenticated-fragments":
                check(process.returncode == 0, f"fragmented response failed: {merged_output(process)}")
                try:
                    check(json.loads(process.stdout) == {"text": "first\nsecond"},
                          f"escaped newline did not survive framing: {process.stdout!r}")
                except json.JSONDecodeError:
                    check(False, f"fragmented response was not JSON: {process.stdout!r}")
            else:
                check(process.returncode != 0, f"{mode}: incomplete/ambiguous response was accepted: {process.stdout!r}")
                if mode == "whole-response-deadline":
                    error = merged_output(process).lower()
                    check("timeout" in error or "timed out" in error,
                          f"slow response failed for a reason other than its deadline: {error!r}")

    # Claude Code reports its own OSC 7501 root record and re-sends it only when it changes,
    # so a late async PreToolUse hook that writes "working" after Claude reported idle would
    # pin the pane at Working. With PROGRAMA_CLAUDE_NATIVE_STATUS=1 the hook leaves the root
    # record and the surface state to Claude, and clears no notifications (PostToolUse does).
    def tool_hook_writes(native: bool, event: str = "pre-tool-use",
                         payload: dict[str, Any] | None = None) -> tuple[bytes, list[dict[str, Any]]]:
        master, slave = os.openpty()
        try:
            with tempfile.TemporaryDirectory(prefix="pcli-", dir="/tmp") as directory:
                env = dict(os.environ)
                for key in ("PROGRAMA_SOCKET", "PROGRAMA_SOCKET_PATH", "PROGRAMA_SOCKET_PASSWORD", "TMUX", "STY",
                            "PROGRAMA_CLAUDE_NATIVE_STATUS"):
                    env.pop(key, None)
                env.update(hook_env, HOME=directory, CFFIXED_USER_HOME=directory,
                           PROGRAMA_CLAUDE_HOOK_STATE_PATH=str(Path(directory) / "sessions.json"),
                           TTY=os.ttyname(slave), TMPDIR=directory)
                if native:
                    env["PROGRAMA_CLAUDE_NATIVE_STATUS"] = "1"
                with SocketRecorder(directory) as recorder:
                    subprocess.run(
                        [CLI_PATH, "--socket", recorder.path, "claude-hook", event],
                        input=json.dumps(payload or {"session_id": "native-status-session", "tool_name": "Bash",
                                                     "tool_input": {"command": "ls"}}),
                        capture_output=True, text=True, check=False, timeout=8.0, env=env,
                        start_new_session=True,
                    )
                frames = list(recorder.frames)
            os.set_blocking(master, False)
            written = b""
            try:
                while chunk := os.read(master, 4096):
                    written += chunk
            except BlockingIOError:
                pass
            return written, frames
        finally:
            os.close(master)
            os.close(slave)

    def root_status_writes(written: bytes) -> list[bytes]:
        return [seq for seq in written.split(b"\x1b]7501;")[1:] if b"id=" not in seq.split(b"\x1b\\")[0]]

    def methods_of(frames: list[dict[str, Any]]) -> list[str]:
        return [str(frame.get("method")) for frame in frames]

    state_methods = {"surface.report_agent_state", "agent.event"}
    hook_written, hook_frames = tool_hook_writes(native=False)
    hook_methods = methods_of(hook_frames)
    native_written, native_frames = tool_hook_writes(native=True)
    native_methods = methods_of(native_frames)
    check(root_status_writes(native_written) == [],
          f"pre-tool-use with native status still wrote the root record: {native_written!r}")
    check(not state_methods & set(native_methods),
          f"pre-tool-use with native status still reported agent state: {native_methods!r}")
    check("notification.clear" not in native_methods,
          f"pre-tool-use with native status cleared notifications: {native_methods!r}")

    # INC-1057: with native status, the synchronous PostToolUse hook tells event routes the agent
    # resumed (a route-only `working` marked `resumed`, which may end a stop for input) and
    # never touches the badge. Without native status it resumes in full (below).
    post_written, post_frames = tool_hook_writes(native=True, event="post-tool-use")
    resumed = [frame.get("params", {}) for frame in post_frames if frame.get("method") == "surface.report_agent_state"]
    check(root_status_writes(post_written) == [], f"post-tool-use wrote a root record: {post_written!r}")
    check("agent.event" not in methods_of(post_frames), f"post-tool-use sent an agent event: {post_frames!r}")
    check(len(resumed) == 1 and resumed[0].get("route_only") is True and resumed[0].get("resumed") is True
          and resumed[0].get("state") == "working" and resumed[0].get("session_id") == "native-status-session"
          and resumed[0].get("workspace_id") == WORKSPACE_ID and resumed[0].get("surface_id") == SURFACE_ID,
          f"post-tool-use with native status sent no route-only resumed working report: {post_frames!r}")
    check("notification.clear" in methods_of(post_frames),
          f"post-tool-use with native status did not clear notifications: {post_frames!r}")

    # INC-1127: PreToolUse is async and can land after its own tool's permission prompt, so it
    # never ends a stop. Without native status it sends one `working` marked `resumed: false`
    # (the liveness clock keeps moving) and nothing else that resumes: no root record, no agent
    # event, no notification clear. The synchronous PostToolUse resumes instead, and a failed tool
    # fires PostToolUseFailure, which the installed hooks route to the same `post-tool-use` command.
    def state_reports(frames: list[dict[str, Any]]) -> list[dict[str, Any]]:
        return [frame.get("params", {}) for frame in frames if frame.get("method") == "surface.report_agent_state"]

    pre_reports = state_reports(hook_frames)
    check(not any(b"state=working" in seq for seq in root_status_writes(hook_written)),
          f"pre-tool-use without native status wrote a root working record: {hook_written!r}")
    check("agent.event" not in hook_methods, f"pre-tool-use without native status sent an agent event: {hook_methods!r}")
    check("notification.clear" not in hook_methods,
          f"pre-tool-use without native status cleared notifications: {hook_methods!r}")
    check(len(pre_reports) == 1 and pre_reports[0].get("state") == "working" and pre_reports[0].get("resumed") is False
          and "route_only" not in pre_reports[0] and pre_reports[0].get("session_id") == "native-status-session"
          and pre_reports[0].get("surface_id") == SURFACE_ID,
          f"pre-tool-use without native status sent no working report marked resumed false: {hook_frames!r}")

    failure_payload = {"session_id": "native-status-session", "hook_event_name": "PostToolUseFailure", "tool_name": "Bash",
                       "tool_input": {"command": "ls /nonexistent"}, "tool_use_id": "toolu_failure",
                       "error": "Exit code 1", "is_interrupt": False, "duration_ms": 12}
    for label, payload in (("post-tool-use", None), ("PostToolUseFailure", failure_payload)):
        resume_written, resume_frames = tool_hook_writes(native=False, event="post-tool-use", payload=payload)
        resume_methods = methods_of(resume_frames)
        resume_reports = state_reports(resume_frames)
        check(any(b"state=working" in seq for seq in root_status_writes(resume_written)),
              f"{label} without native status wrote no root working record: {resume_written!r}")
        check(len(resume_reports) == 1 and resume_reports[0].get("state") == "working"
              and "resumed" not in resume_reports[0] and "route_only" not in resume_reports[0]
              and resume_reports[0].get("workspace_id") == WORKSPACE_ID
              and resume_reports[0].get("surface_id") == SURFACE_ID,
              f"{label} without native status sent no plain working report: {resume_frames!r}")
        events = [frame.get("params", {}).get("event_type") for frame in resume_frames if frame.get("method") == "agent.event"]
        check(events == ["item.completed"], f"{label} without native status sent agent events {events!r}")
        check("notification.clear" in resume_methods,
              f"{label} without native status did not clear notifications: {resume_methods!r}")

    # The async PreToolUse can land after a helper's own permission prompt marked its child record
    # blocked, so the helper's child `working` comes from the synchronous PostToolUse instead.
    def child_status_writes(written: bytes) -> list[bytes]:
        heads = [seq.split(b"\x1b\\")[0] for seq in written.split(b"\x1b]7501;")[1:]]
        return [head for head in heads if b"id=agents/" in head]

    helper_call = {"session_id": "native-status-session", "agent_id": HELPER_AGENT_ID, "agent_type": "Explore",
                   "tool_name": "Bash", "tool_input": {"command": "ls"}, "tool_use_id": "toolu_helper"}
    helper_pre_written, _ = tool_hook_writes(native=False, event="pre-tool-use", payload=helper_call)
    check(child_status_writes(helper_pre_written) == [],
          f"a helper's pre-tool-use wrote its child record: {helper_pre_written!r}")
    helper_post_written, _ = tool_hook_writes(native=False, event="post-tool-use", payload=helper_call)
    helper_children = child_status_writes(helper_post_written)
    check(len(helper_children) == 1 and b"state=working" in helper_children[0],
          f"a helper's post-tool-use wrote no working child record: {helper_post_written!r}")

    # A finished tool ends a stop for input only once no agent still waits on a permission request.
    # The PermissionRequest hook records each agent's open request, and that agent's next finished
    # tool resolves it, even when another hook's `updatedInput` or an edit in the dialog changed the
    # tool's input. While another agent's request is open a finished tool sends nothing, so a
    # parallel helper's finished Read cannot flip a showing dialog back to Working or clear its
    # notification. With no recorded request a finished tool resumes. A nested session's Stop or
    # SessionEnd drops only its own requests, online and with programa unreachable. The main
    # agent's Stop drops only the main agent's request: a background helper's stays open.
    resume_methods_set = {"surface.report_agent_state", "agent.event", "notification.clear"}
    with tempfile.TemporaryDirectory(prefix="pcli-", dir="/tmp") as directory:
        keyed_env = dict(hook_env, PROGRAMA_CLAUDE_HOOK_STATE_PATH=str(Path(directory) / "sessions.json"),
                         TMPDIR=directory, PROGRAMA_CLAUDE_NATIVE_STATUS="0")
        with SocketRecorder(directory) as recorder:
            def keyed_hook(event: str, payload: dict[str, Any]) -> list[dict[str, Any]]:
                before = len(recorder.frames)
                ran = run_cli(recorder.path, ["claude-hook", event], env_overrides=keyed_env,
                              input_text=json.dumps({"session_id": "keyed-session", **payload}))
                check(ran.returncode == 0, f"claude-hook {event} failed: {merged_output(ran)!r}")
                return recorder.frames[before:]

            def tool_call(agent_id: str | None, command: str, **extra: Any) -> dict[str, Any]:
                call: dict[str, Any] = {"tool_name": "Bash", "tool_input": {"command": command}, **extra}
                if agent_id is not None:
                    call["agent_id"] = agent_id
                return call

            def check_held(label: str, frames: list[dict[str, Any]]) -> None:
                sent = [m for m in methods_of(frames) if m in resume_methods_set]
                check(not sent, f"{label} resumed a stop it did not raise: {frames!r}")

            def check_resumed(label: str, frames: list[dict[str, Any]]) -> None:
                reports = state_reports(frames)
                check(any(r.get("state") == "working" and r.get("surface_id") == SURFACE_ID for r in reports),
                      f"{label} sent no working report: {frames!r}")
                check("notification.clear" in methods_of(frames), f"{label} did not clear notifications: {frames!r}")

            check_resumed("a post-tool-use with no recorded request",
                          keyed_hook("post-tool-use", tool_call(HELPER_AGENT_ID, "a", tool_use_id="toolu_first")))
            requested = keyed_hook("permission-request", tool_call(HELPER_AGENT_ID, "a"))
            check(not set(methods_of(requested)) & (resume_methods_set | {"agent.needs_input"}),
                  f"permission-request reported to the app: {requested!r}")
            check_held("another helper's post-tool-use",
                       keyed_hook("post-tool-use", tool_call(DESCENDANT_AGENT_ID, "a", tool_use_id="toolu_other")))
            check_held("the main agent's post-tool-use during a helper's request",
                       keyed_hook("post-tool-use", tool_call(None, "a", tool_use_id="toolu_main")))
            check_resumed("the requesting helper's post-tool-use with changed input",
                          keyed_hook("post-tool-use", tool_call(HELPER_AGENT_ID, "b", tool_use_id="toolu_b")))
            check_resumed("a post-tool-use after the request was answered",
                          keyed_hook("post-tool-use", tool_call(DESCENDANT_AGENT_ID, "a", tool_use_id="toolu_next")))

            keyed_hook("permission-request", tool_call(None, "main"))
            check_held("a helper's post-tool-use during the main agent's request",
                       keyed_hook("post-tool-use", tool_call(HELPER_AGENT_ID, "main", tool_use_id="toolu_helper")))
            check_resumed("the main agent's post-tool-use for its request",
                          keyed_hook("post-tool-use", tool_call(None, "main", tool_use_id="toolu_main_ok")))

            keyed_hook("permission-request", tool_call(HELPER_AGENT_ID, "fails"))
            check_resumed("a matching PostToolUseFailure",
                          keyed_hook("post-tool-use", tool_call(HELPER_AGENT_ID, "fails", tool_use_id="toolu_fail",
                                                                hook_event_name="PostToolUseFailure",
                                                                error="Exit code 1", is_interrupt=False)))

            keyed_hook("permission-request", tool_call(HELPER_AGENT_ID, "denied"))
            keyed_hook("prompt-submit", {})
            check_resumed("a post-tool-use after the next prompt",
                          keyed_hook("post-tool-use", tool_call(DESCENDANT_AGENT_ID, "x", tool_use_id="toolu_after")))

            keyed_hook("permission-request", tool_call(HELPER_AGENT_ID, "first"))
            keyed_hook("permission-request", tool_call(DESCENDANT_AGENT_ID, "second"))
            check_held("the second helper's post-tool-use while the first helper's request is open",
                       keyed_hook("post-tool-use", tool_call(DESCENDANT_AGENT_ID, "second", tool_use_id="toolu_2nd")))
            check_resumed("the first helper's post-tool-use once no request is left",
                          keyed_hook("post-tool-use", tool_call(HELPER_AGENT_ID, "first", tool_use_id="toolu_1st")))

            keyed_hook("permission-request", tool_call(None, "parent"))
            keyed_hook("stop", {"session_id": "nested-session"})
            keyed_hook("session-end", {"session_id": "nested-session"})
            check_held("a post-tool-use after a nested session ended",
                       keyed_hook("post-tool-use", tool_call(HELPER_AGENT_ID, "x", tool_use_id="toolu_nested")))
            keyed_hook("stop", {})
            check_resumed("a post-tool-use after the parent session's stop",
                          keyed_hook("post-tool-use", tool_call(HELPER_AGENT_ID, "x", tool_use_id="toolu_parent")))

            dead_socket = os.path.join(directory, "missing.sock")

            def dead_hook(event: str, payload: dict[str, Any]) -> None:
                ran = run_cli(dead_socket, ["claude-hook", event], env_overrides=dict(keyed_env, TMUX="1"),
                              input_text=json.dumps({"session_id": "keyed-session", **payload}))
                check(ran.returncode == 0 and ran.stdout.strip() == "OK",
                      f"claude-hook {event} on a dead socket failed: {merged_output(ran)!r}")

            dead_hook("permission-request", tool_call(None, "offline"))
            dead_hook("stop", {"session_id": "nested-session"})
            check_held("a post-tool-use after a nested session's offline stop",
                       keyed_hook("post-tool-use", tool_call(HELPER_AGENT_ID, "x", tool_use_id="toolu_offline_nested")))
            dead_hook("stop", {})
            check_resumed("a post-tool-use after the parent session's offline stop",
                          keyed_hook("post-tool-use", tool_call(HELPER_AGENT_ID, "x", tool_use_id="toolu_offline_parent")))

            # A helper that ends, say after a denied tool, drops its own request at SubagentStop.
            # SubagentStop never resumes itself; the next finished tool decides.
            keyed_hook("permission-request", tool_call(HELPER_AGENT_ID, "denied"))
            keyed_hook("permission-request", tool_call(DESCENDANT_AGENT_ID, "answered"))
            check_held("the ended helper's subagent-stop",
                       keyed_hook("subagent-stop", {"agent_id": HELPER_AGENT_ID, "agent_type": "Explore"}))
            check_resumed("the other helper's post-tool-use after the first helper ended",
                          keyed_hook("post-tool-use", tool_call(DESCENDANT_AGENT_ID, "answered", tool_use_id="toolu_end")))

            keyed_hook("permission-request", tool_call(None, "main"))
            keyed_hook("subagent-stop", {"agent_type": "Explore"})
            check_held("a helper's post-tool-use after a subagent-stop without an agent id",
                       keyed_hook("post-tool-use", tool_call(HELPER_AGENT_ID, "x", tool_use_id="toolu_noid")))
            check_resumed("the main agent's post-tool-use after a subagent-stop without an agent id",
                          keyed_hook("post-tool-use", tool_call(None, "main", tool_use_id="toolu_main_done")))

            dead_hook("permission-request", tool_call(HELPER_AGENT_ID, "offline-denied"))
            dead_hook("subagent-stop", {"agent_id": HELPER_AGENT_ID, "agent_type": "Explore"})
            check_resumed("a post-tool-use after a helper's offline subagent-stop",
                          keyed_hook("post-tool-use", tool_call(None, "x", tool_use_id="toolu_offline_end")))

            # The main agent's Stop ends its own turn, not a background helper's open request: the
            # request stays, the Stop reports no idle state over the stop for input, and only the
            # helper's own finished tool resumes. The same holds with programa unreachable.
            keyed_hook("permission-request", tool_call(HELPER_AGENT_ID, "background"))
            stopped = keyed_hook("stop", {})
            check(not any(r.get("state") == "idle" for r in state_reports(stopped)),
                  f"the main agent's stop reported idle while a helper's request was open: {stopped!r}")
            check_held("the main agent's post-tool-use after its stop during a helper's request",
                       keyed_hook("post-tool-use", tool_call(None, "x", tool_use_id="toolu_stop_main")))
            check_resumed("the helper's post-tool-use after the main agent's stop",
                          keyed_hook("post-tool-use", tool_call(HELPER_AGENT_ID, "background",
                                                                tool_use_id="toolu_stop_helper")))
            dead_hook("permission-request", tool_call(HELPER_AGENT_ID, "offline-background"))
            dead_hook("stop", {})
            check_held("the main agent's post-tool-use after its offline stop during a helper's request",
                       keyed_hook("post-tool-use", tool_call(None, "x", tool_use_id="toolu_offline_stop_main")))
            check_resumed("the helper's post-tool-use after the main agent's offline stop",
                          keyed_hook("post-tool-use", tool_call(HELPER_AGENT_ID, "offline-background",
                                                                tool_use_id="toolu_offline_stop_helper")))

    # Saved session state never overrides a live Notification hook. A question left open by
    # AskUserQuestion is closed by the next finished tool, so a later permission_prompt is a real
    # approval (kind permission, never question). A Stop's saved "Completed" never replaces a
    # classified Permission subtitle, and a new prompt drops the previous turn's saved message.
    with tempfile.TemporaryDirectory(prefix="pcli-", dir="/tmp") as directory:
        saved_env = dict(hook_env, PROGRAMA_CLAUDE_HOOK_STATE_PATH=str(Path(directory) / "sessions.json"),
                         TMPDIR=directory, PROGRAMA_CLAUDE_NATIVE_STATUS="0")
        with SocketRecorder(directory) as recorder:
            def saved_hook(event: str, payload: dict[str, Any]) -> list[dict[str, Any]]:
                before = len(recorder.frames)
                ran = run_cli(recorder.path, ["claude-hook", event], env_overrides=saved_env,
                              input_text=json.dumps({"session_id": "saved-state-session", "cwd": "/tmp/proj", **payload}))
                check(ran.returncode == 0, f"claude-hook {event} failed: {merged_output(ran)!r}")
                return recorder.frames[before:]

            def needs_input(frames: list[dict[str, Any]]) -> list[dict[str, Any]]:
                return [f.get("params", {}) for f in frames if f.get("method") == "agent.needs_input"]

            saved_hook("session-start", {})
            saved_hook("pre-tool-use", {"tool_name": "AskUserQuestion", "tool_input": {
                "questions": [{"question": "Which one?", "options": [{"label": "A"}]}]}})
            saved_hook("post-tool-use", {"tool_name": "AskUserQuestion", "tool_input": {}})
            approval = needs_input(saved_hook("notification", {
                "notification_type": "permission_prompt", "message": "Claude needs your permission to use Bash"}))
            check(len(approval) == 1 and approval[0].get("kind") == "permission",
                  f"a permission_prompt after the question closed was not a permission: {approval!r}")

            # A declined question fires no post-tool-use. Another tool's PermissionRequest, which
            # runs before its Notification, still closes the question.
            saved_hook("pre-tool-use", {"tool_name": "AskUserQuestion", "tool_input": {
                "questions": [{"question": "Which two?", "options": [{"label": "B"}]}]}})
            saved_hook("permission-request", {"tool_name": "Bash", "tool_input": {"command": "ls"}})
            declined = needs_input(saved_hook("notification", {
                "notification_type": "permission_prompt", "message": "Claude needs your permission to use Bash"}))
            check(len(declined) == 1 and declined[0].get("kind") == "permission",
                  f"a Bash approval after a declined question was not a permission: {declined!r}")

            # Claude's Notification names only the tool; the PermissionRequest before it supplies the
            # command, so the phone can show what it would allow. The saved command is read once, and
            # never while another agent's request is also open in the terminal.
            check(declined and declined[0].get("body") == "Permission to run: ls",
                  f"a Claude approval did not carry its PermissionRequest's command: {declined!r}")
            repeated = needs_input(saved_hook("notification", {
                "notification_type": "permission_prompt", "message": "Claude needs your permission to use Bash"}))
            check(len(repeated) == 1 and "Permission to run" not in repeated[0].get("body", ""),
                  f"a second Notification reused an approval's saved command: {repeated!r}")
            saved_hook("permission-request", {"tool_name": "Bash", "tool_input": {"command": "make deploy"}})
            saved_hook("permission-request", {"tool_name": "Bash", "agent_id": HELPER_AGENT_ID,
                                              "tool_input": {"command": "rm -rf build"}})
            queued = needs_input(saved_hook("notification", {
                "notification_type": "permission_prompt", "message": "Claude needs your permission to use Bash"}))
            check(len(queued) == 1 and "Permission to run" not in queued[0].get("body", ""),
                  f"an approval named a command while two agents' requests were open: {queued!r}")

            saved_hook("stop", {})
            stale = needs_input(saved_hook("notification", {
                "notification_type": "permission_prompt", "message": "Claude needs your attention"}))
            check(len(stale) == 1 and stale[0].get("kind") == "permission",
                  f"a saved Completed replaced a classified Permission: {stale!r}")

            saved_hook("stop", {})
            saved_hook("prompt-submit", {})
            fresh = needs_input(saved_hook("notification", {
                "notification_type": "elicitation_dialog", "message": "Claude needs your attention"}))
            check(len(fresh) == 1 and "Completed" not in json.dumps(fresh[0]) and "completed" not in json.dumps(fresh[0]),
                  f"a new prompt kept the previous turn's saved message: {fresh!r}")

            saved_hook("stop", {})
            idle = needs_input(saved_hook("notification", {
                "notification_type": "idle_prompt", "message": "Claude is waiting for your input"}))
            check(idle == [], f"Claude's idle reminder after a finished turn was reported as needing input: {idle!r}")

            # A pick is one digit, so a question with more than nine options reports nine.
            saved_hook("prompt-submit", {})
            saved_hook("pre-tool-use", {"tool_name": "AskUserQuestion", "tool_input": {
                "questions": [{"question": "Which file?", "options": [{"label": f"f{n}"} for n in range(12)]}]}})
            many = needs_input(saved_hook("notification", {
                "notification_type": "permission_prompt", "message": "Claude needs your permission to use AskUserQuestion"}))
            check(len(many) == 1 and many[0].get("option_count") == 9,
                  f"a twelve-option question did not report nine options: {many!r}")
            check(many[0].get("option_labels") == [f"f{n}" for n in range(9)],
                  f"a twelve-option question did not report its first nine labels: {many!r}")

            long_label = "a" * 100
            saved_hook("prompt-submit", {})
            saved_hook("pre-tool-use", {"tool_name": "AskUserQuestion", "tool_input": {
                "questions": [{"question": "Which label?", "options": [{"label": long_label}, {"label": "B"}]}]}})
            truncated = needs_input(saved_hook("notification", {
                "notification_type": "permission_prompt", "message": "Claude needs your permission to use AskUserQuestion"}))
            check(len(truncated) == 1 and truncated[0].get("option_count") == 2
                  and truncated[0].get("option_labels") == [long_label[:59] + "…", "B"],
                  f"a two-option question did not cap its long label at 60 characters: {truncated!r}")

            # The phone allows the command its card shows, so a command the one-line summary or the
            # `|` to `¦` swap would change is marked cut off, and a plain pipe is not.
            def approval(tool: str, tool_input: dict[str, Any]) -> dict[str, Any]:
                saved_hook("permission-request", {"tool_name": tool, "tool_input": tool_input})
                sent = needs_input(saved_hook("notification", {
                    "notification_type": "permission_prompt", "message": f"Claude needs your permission to use {tool}"}))
                return sent[0] if len(sent) == 1 else {"body": repr(sent)}

            def approval_body(command: str) -> str:
                return approval("Bash", {"command": command}).get("body", "")

            for label, command in [("a double space", "ls  -la"), ("a tab", "ls\t-la"),
                                   ("a no-break space", "ls\u00a0-la"), ("a literal broken bar", "echo a\u00a6b")]:
                body = approval_body(command)
                check(body.endswith("…"), f"a command with {label} was not marked cut off: {body!r}")
            piped = approval_body("ls | wc -l")
            check(piped == "Permission to run: ls ¦ wc -l", f"a plain piped command was changed or cut off: {piped!r}")

            # A command reaches the card as typed, paths, URLs, branches and long names included. So do
            # accented and Japanese text, and a word all in one alphabet.
            for command in [
                "cat /etc/hosts", "cat Sources/App.swift", "./scripts/build.sh", "git diff origin/main",
                "curl https://example.com", "npm i @darkroom/ui",
                "git switch franco/inc-2935-phone-paths-with-a-long-name", "cat ~/Developer/app/README.md",
                "ls /usr/local/bin", "git show ca0bcb94", "cat docs/keyboard-shortcuts.md",
                "swift test --filter TerminalNotificationStoreTests/testAnApprovalBannerNamesNoPath",
                "cargo test auth::tests::login", "docker run --user 1000:1000 alpine:3.20",
                "sudo pacman -S foo", "arp -a 00:1a:2b:3c:4d:5e", "ssh -p 2222 host ls",
                'git commit -m "arregla la sesión y añade más caché"', 'git commit -m "通知の表示を直す"',
                'git commit -m "исправить sync"',
                "docker login registry.example.com", "gh auth login --web", "http example.com/items",
                "az login --tenant example", "helm registry logout registry.example.com", "heroku config -a demo",
                "sudo -u root pacman -S foo", 'mysql -e "select 1; select 2" app',
                # Built to make the `sudo` rule try every split of `==`: it must finish.
                "sudo" + " -a==b" * 100,
            ]:
                sent = approval("Bash", {"command": command})
                check(sent.get("body") == f"Permission to run: {command}"
                      and sent.get("request", {}).get("command") == command,
                      f"a Claude command was not shown as typed: {command!r} became {sent!r}")

            # Emails and most keys are hidden before they reach the app, also inside
            # a path or a URL, and a command that hides one no longer reads as the one Allow would
            # approve, so it is cut off.
            commit = "9fceb02d0ae598e95dc970b74767f19372d61af8"
            for command, secret in [
                ("git log --author me@example.com", "me@example.com"),
                ("echo sk-" + "abcdefghijklmnop", "abcdefghijklmnop"),
                ("echo rk-" + "test-abcdef", "abcdef"),
                ("echo ghp_" + "abcdefghijkl", "abcdefghijkl"),
                ("echo github_pat_" + "11ABCDEFG0", "11ABCDEFG0"),
                ("echo xoxb-" + "123456789012-abcdef", "123456789012"),
                ("echo AKIA" + "IOSFODNN7EXAMPLE", "IOSFODNN7"),
                ("echo eyJhbGciOiJIUzI1NiJ9." + "eyJzdWIiOiIxIn0.c2lnbmF0dXJl", "c2lnbmF0dXJl"),
                ('curl -H "Authorization: Bearer hunter2" https://example.com', "hunter2"),
                ("curl -H 'X-Api-Key: hunter2 hunter3' https://example.com", "hunter"),
                ("TOKEN=hunter2 make deploy", "hunter2"),
                ('DB_PASSWORD="hunter2 hunter3" make deploy', "hunter"),
                ("tool --password hunter2", "hunter2"),
                ("tool --api-key=hunter2", "hunter2"),
                ("mysql -u root -phunter2 app", "hunter2"),
                ("curl -u admin:hunter2 https://example.com", "hunter2"),
                ("curl https://user:hunter2@example.com/a", "hunter2"),
                ("curl https://example.com/a?token=hunter2", "hunter2"),
                ('curl "https://example.com/a?x=1&key=hunter2&y=2"', "hunter2"),
                ("curl https://example.com/a?x=1&sig=hunter2", "hunter2"),
                ("cat ~/keys/ghp_" + "abcdefghijkl/readme", "abcdefghijkl"),
                ("cat /srv/aB3xK9mQ2pL7vR4tZ8/config.json", "aB3xK9mQ2pL7vR4tZ8"),
                ("curl https://example.com/hook/wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY", "K7MDENG"),
                ("echo c2VjcmV0LXZhbHVlLWhlcmUtMTIzNDU2Nzg5MA==", "c2VjcmV0"),
                ("claude --resume 550e8400-e29b-41d4-a716-446655440000", "550e8400"),
                ("curl https://example.com/hook/12345678-1234-4123-8123-123456789012", "123456789012"),
                ("echo abcdefab-cdef-abcd-abcd-abcdefabcdef", "abcdefabcdef"),
                ("echo ABCDEFAB-CDEF-ABCD-ABCD-ABCDEFABCDEF", "ABCDEFABCDEF"),
                ("echo id_12345678_1234_4123_8123_123456789012", "123456789012"),
                ("echo ghp_" + "12345678-1234-4123-8123-123456789012", "123456789012"),
                ("echo 1234 5678 9abc 12345678-1234-4123-8123-123456789012", "123456789012"),
                # What is joined to a UUID can be the rest of the key.
                ("echo sk-" + "12345678-1234-4123-8123-123456789012-abc123", "abc123"),
                ("curl https://host/hook/12345678-1234-4123-8123-123456789012/Ab3xK9q", "Ab3xK9q"),
                ("psql -c \"CREATE USER app WITH PASSWORD 'hunter2'\"", "hunter2"),
                ("mysql -e \"CREATE USER app IDENTIFIED BY 'hunter2'\"", "hunter2"),
                ("curl -sSu admin:hunter2 https://api.example.com", "hunter2"),
                ("run 'os.environ[\"DB_PASSWORD\"]=\"hunter2\"'", "hunter2"),
                ("run 'headers[\"Authorization\"]=\"hunter2\"'", "hunter2"),
                ("mongosh -u admin -p hunter2", "hunter2"),
                ("sqlcmd -U sa -P hunter2", "hunter2"),
                ("ldapsearch -w hunter2", "hunter2"),
                ("zip -P hunter2 a.zip b", "hunter2"),
                ("7z a -phunter2 a.7z", "hunter2"),
                ("lftp -u user,hunter2 host", "hunter2"),
                ("echo hunter2 | sudo -S make install", "hunter2"),
                ('echo hunter2 | sudo -p "Password: " -S make install', "hunter2"),
                ("echo hunter2 | docker login -u app --password-stdin", "hunter2"),
                ("echo unused | echo hunter2 | sudo -S id", "hunter2"),
                ("echo hunter2 |\n  docker login --password-stdin", "hunter2"),
                ("echo hunter2 " + "x" * 910 + " | gh auth login --with-token", "hunter2"),
                ("mysql -p-hunter2 app", "hunter2"),
                ("mysql app " + chr(92) + "\n-phunter2", "hunter2"),
                ("mysql app " + chr(92) + "\r\n-phunter2", "hunter2"),
                ("mysql app " + chr(96) + "\r\n-phunter2", "hunter2"),
                ("mysql app ^\n-phunter2", "hunter2"),
                ("HTTP.EXE -a app:hunter2 example.com", "hunter2"),
                ("AZ.EXE LOGIN -u app -p hunter2", "hunter2"),
                ("zip.exe -P hunter2 file.zip file", "hunter2"),
                ("LFTP.EXE -u app,hunter2 host", "hunter2"),
                ("echo hunter2 | gh auth login --with-token", "hunter2"),
                ("echo 'app:hunter2|x' | sudo chpasswd", "hunter2"),
                ("chpasswd <<< 'app:hunter2'", "hunter2"),
                ("chpasswd <<EOF\napp:hunter2\nEOF", "hunter2"),
                ("http -a app:hunter2 example.com", "hunter2"),
                ("https -aapp:hunter2 example.com", "hunter2"),
                ("az login -u app -p hunter2", "hunter2"),
                ("helm registry login registry.example.com -u app -p hunter2", "hunter2"),
                ("heroku config:set -a demo DATABASE_URL=hunter2", "hunter2"),
                ("mysql -e \"ALTER USER app IDENTIFIED WITH caching_sha2_password BY 'hunter2'\"", "hunter2"),
                ("psql -c \"ALTER ROLE app WITH PASSWORD 'part''hunter2'\"", "hunter2"),
                ("mysql -e \"ALTER USER app IDENTIFIED BY 'part\\'hunter2'\"", "hunter2"),
                ('mysql -e "select 1; select 2" -phunter2', "hunter2"),
                ('sqlcmd -Q "select 1 | 2" -P hunter2', "hunter2"),
                ("fly secrets set DB=hunter2", "hunter2"),
                ("kubectl create secret generic x --from-literal=db=hunter2", "hunter2"),
                ("run '[\"--password\",\"hunter2\"]'", "hunter2"),
                ("curl https://example.com/?next=%2Fcb%3Ftoken%3Dhunter2", "hunter2"),
                ("echo '<password>hunter2</password>'", "hunter2"),
                ('MNEMONIC="hunter2 hunter3" run', "hunter"),
                ("CREDS=hunter2 run", "hunter2"),
                ("CLAVE=hunter2 run", "hunter2"),
                ("CONTRASEÑA=hunter2 run", "hunter2"),
                ("echo a1:b2:c3:d4:e5:f6:a7:b8:c9", "a1:b2"),
                ("echo a1 b2 c3 d4 e5 f6 a7 b8 c9", "a1 b2"),
                # A full commit hash cannot be told from a 40-digit hex key, so it is hidden too.
                (f"git show {commit}", commit),
            ]:
                sent = approval("Bash", {"command": command})
                check(secret not in json.dumps(sent) and sent.get("body", "").endswith("…")
                      and sent.get("request", {}).get("command", "").endswith("…"),
                      f"a Claude command showed a key or was not cut off: {command!r} became {sent!r}")

            # A command that can read as another one, or that takes a secret from elsewhere, is cut off.
            for command in [
                "mv \u05d0.txt \u05d1.txt", "cat \u0645\u0644\u0641.txt", "curl https://g\u0456thub.com",
                "cat \u0430pp.swift", "cat \u03bfutput.log", "cat pw.txt | sudo -S make install",
                "cat \u0585utput.log", "cat out\u13a2ut.log", "\uff52\uff4d file", "\U0001d42b\U0001d426 file",
                "sudo" + " -a==b" * 100 + " -S make install",
                'cat pw.txt | sudo -p "Password for deploy " -S id',
                "docker login -u app --password-stdin < pw.txt",
                "gh auth login --with-token < pw.txt",
                "chpasswd < users.txt",
            ]:
                body = approval_body(command)
                check(body.startswith("Permission to run: ") and body.endswith("…"),
                      f"a command that can mislead kept Allow: {command!r} became {body!r}")

            # A tool with inputs the card leaves out does more than its command says, so it is cut off.
            for name in ["mcp__box__exec", "mcp__prod__shell", "remoteBash"]:
                external = approval(name, {"command": "rm", "args": ["-rf", "build"]})
                check(external.get("body") == f"Permission to use {name}"
                      and external.get("request", {}).get("tool") == name
                      and "command" not in external["request"], f"an external tool looked local: {external!r}")
            partial = approval("Bash", {"command": "rm", "args": ["-rf", "build"]})
            check(partial.get("body") == "Permission to run: rm …", f"a tool's other inputs were dropped silently: {partial!r}")
            whole = approval("Bash", {"command": "make", "description": "Build", "timeout": 1000, "run_in_background": True})
            check(whole.get("body") == "Permission to run: make", f"a plain Bash call was cut off: {whole!r}")

            # A file tool's card names the file, long names included, but not a key in its path.
            edit = approval("Edit", {"file_path": "/tmp/proj/Sources/TerminalNotificationStoreBannerText.swift"})
            check(edit.get("request", {}).get("path") == "Sources/TerminalNotificationStoreBannerText.swift",
                  f"a Claude file approval did not show its path: {edit!r}")
            keyed = approval("Edit", {"file_path": "/tmp/proj/ghp_" + "abcdefghijkl"})
            check("abcdefghijkl" not in json.dumps(keyed), f"a Claude file approval showed a key: {keyed!r}")

            # Codex's approvals follow the same rule. No session id, so its store is not written.
            before = len(recorder.frames)
            external = run_cli(recorder.path, ["codex-hook", "notification"], env_overrides=saved_env,
                               input_text=json.dumps({
                                   "hook_event_name": "PermissionRequest", "message": "Permission to run: ls",
                                   "tool_name": "mcp__prod__shell", "tool_input": {"command": "rm"}}))
            sent = needs_input(recorder.frames[before:])
            check(external.returncode == 0 and len(sent) == 1
                  and sent[0].get("body") == "Permission to use mcp__prod__shell"
                  and sent[0].get("request", {}).get("tool") == "mcp__prod__shell",
                  f"free text overrode the Codex tool: {sent!r}")
            for command, shown in [
                ("cat /etc/hosts", "cat /etc/hosts"),
                ("mysql app\nother-command -p public", "mysql app other-command -p public …"),
                ("TOKEN=hunter2 cat /etc/hosts", "TOKEN=<token> cat /etc/hosts …"),
                ("git log --author me@example.com", "git log --author <email> …"),
            ]:
                before = len(recorder.frames)
                codex = run_cli(recorder.path, ["codex-hook", "notification"], env_overrides=saved_env,
                                input_text=json.dumps({
                                    "cwd": "/tmp/proj", "hook_event_name": "PermissionRequest",
                                    "tool_name": "Bash", "tool_input": {"command": command}}))
                check(codex.returncode == 0, f"codex-hook notification failed: {merged_output(codex)!r}")
                sent = needs_input(recorder.frames[before:])
                check(len(sent) == 1 and sent[0].get("body") == f"Permission to run: {shown}"
                      and sent[0].get("request", {}).get("command") == shown,
                      f"a Codex approval did not follow the card's rule: {command!r} became {sent!r}")

            # Saved approval text whose Notification never came is dropped once the agent moves on: its
            # next tool starting or the turn ending. A late PreToolUse for the same call keeps it.
            def bash_notification() -> str:
                sent = needs_input(saved_hook("notification", {
                    "notification_type": "permission_prompt", "message": "Claude needs your permission to use Bash"}))
                return sent[0].get("body", "") if len(sent) == 1 else repr(sent)

            saved_hook("permission-request", {"tool_name": "Bash", "tool_input": {"command": "make deploy"}})
            saved_hook("pre-tool-use", {"tool_name": "Bash", "tool_input": {"command": "ls"}})
            moved_on = bash_notification()
            check("Permission to run" not in moved_on, f"a later tool's approval took a stale saved command: {moved_on!r}")
            saved_hook("permission-request", {"tool_name": "Bash", "tool_input": {"command": "make deploy"}})
            saved_hook("pre-tool-use", {"tool_name": "Bash", "tool_input": {"command": "make deploy"}})
            late = bash_notification()
            check(late == "Permission to run: make deploy", f"a late PreToolUse for the same call dropped its command: {late!r}")
            stored = (Path(directory) / "sessions.json").read_text()
            check("make deploy" not in stored, f"the session store kept an approval's command: {stored!r}")
            saved_hook("permission-request", {"tool_name": "Bash", "tool_input": {"command": "make deploy"}})
            saved_hook("stop", {})
            ended = bash_notification()
            check("Permission to run" not in ended, f"an approval after the turn ended took a stale saved command: {ended!r}")

            # The session store holds prompts and commands, so only its owner may read it.
            store_mode = (Path(directory) / "sessions.json").stat().st_mode & 0o777
            check(store_mode == 0o600, f"the hook session store is not owner-only: {oct(store_mode)}")

    # A question belongs to the agent that asked it. A question reaches the app as `question`, which
    # the socket may type into, so a helper's approval never reads as the main agent's open
    # question: not when the main agent's async PreToolUse lands after the helper's
    # PermissionRequest, and not when the helper's Notification carries no agent id. A helper's
    # tools never close the main agent's question. With programa unreachable, a finished tool, a
    # new prompt and a Stop still close it, and a late PreToolUse never reopens an answered one.
    with tempfile.TemporaryDirectory(prefix="pcli-", dir="/tmp") as directory:
        owner_env = dict(hook_env, PROGRAMA_CLAUDE_HOOK_STATE_PATH=str(Path(directory) / "sessions.json"),
                         TMPDIR=directory, PROGRAMA_CLAUDE_NATIVE_STATUS="0", TMUX="1")
        dead_owner_socket = os.path.join(directory, "missing.sock")
        with SocketRecorder(directory) as recorder:
            def owner_hook(event: str, payload: dict[str, Any], online: bool = True) -> list[dict[str, Any]]:
                before = len(recorder.frames)
                ran = run_cli(recorder.path if online else dead_owner_socket, ["claude-hook", event],
                              env_overrides=owner_env,
                              input_text=json.dumps({"session_id": "owner-session", "cwd": "/tmp/proj", **payload}))
                check(ran.returncode == 0 and ran.stdout.strip() == "OK",
                      f"claude-hook {event} (online={online}) failed: {merged_output(ran)!r}")
                return recorder.frames[before:]

            def prompt_kind(payload: dict[str, Any]) -> str:
                sent = [f.get("params", {}) for f in owner_hook("notification", payload)
                        if f.get("method") == "agent.needs_input"]
                return str(sent[0].get("kind")) if len(sent) == 1 else repr(sent)

            ask = {"tool_name": "AskUserQuestion", "tool_input": {
                "questions": [{"question": "Which one?", "options": [{"label": "A"}]}]}}
            helper_bash = {"tool_name": "Bash", "agent_id": HELPER_AGENT_ID, "tool_input": {"command": "ls"}}
            bash_prompt = {"notification_type": "permission_prompt",
                           "message": "Claude needs your permission to use Bash"}
            ask_prompt = {"notification_type": "permission_prompt",
                          "message": "Claude needs your permission to use AskUserQuestion"}

            owner_hook("session-start", {})
            owner_hook("prompt-submit", {})
            owner_hook("permission-request", helper_bash)
            owner_hook("pre-tool-use", dict(ask, tool_use_id="toolu_ask_1"))
            kind = prompt_kind(dict(bash_prompt, agent_id=HELPER_AGENT_ID))
            check(kind == "permission", f"a helper's approval read as the main agent's open question: {kind}")
            kind = prompt_kind(bash_prompt)
            check(kind == "permission",
                  f"a helper's approval without an agent id read as the main agent's open question: {kind}")
            owner_hook("post-tool-use", dict(helper_bash, tool_use_id="toolu_helper_1"))
            kind = prompt_kind(ask_prompt)
            check(kind == "question", f"a helper's finished tool closed the main agent's question: {kind}")
            owner_hook("permission-request", helper_bash)
            kind = prompt_kind(dict(bash_prompt, agent_id=HELPER_AGENT_ID))
            check(kind == "permission", f"a helper's second approval read as the main agent's question: {kind}")
            owner_hook("post-tool-use", dict(helper_bash, tool_use_id="toolu_helper_2"))
            kind = prompt_kind(ask_prompt)
            check(kind == "question", f"a helper's permission request closed the main agent's question: {kind}")

            owner_hook("post-tool-use", dict(ask, tool_use_id="toolu_ask_1"), online=False)
            kind = prompt_kind(bash_prompt)
            check(kind == "permission", f"an offline post-tool-use left the question open: {kind}")

            owner_hook("pre-tool-use", dict(ask, tool_use_id="toolu_ask_2"))
            owner_hook("prompt-submit", {}, online=False)
            fresh = [f.get("params", {}) for f in owner_hook("notification", {
                "notification_type": "elicitation_dialog", "message": "Claude needs your attention"})
                if f.get("method") == "agent.needs_input"]
            check(len(fresh) == 1 and "Which one?" not in json.dumps(fresh[0]),
                  f"an offline prompt-submit kept the saved question: {fresh!r}")

            owner_hook("pre-tool-use", dict(ask, tool_use_id="toolu_ask_3"))
            owner_hook("stop", {}, online=False)
            kind = prompt_kind(bash_prompt)
            check(kind == "permission", f"an offline stop left the question open: {kind}")

            owner_hook("prompt-submit", {})
            owner_hook("post-tool-use", dict(ask, tool_use_id="toolu_ask_4"))
            owner_hook("pre-tool-use", dict(ask, tool_use_id="toolu_ask_4"))
            kind = prompt_kind(bash_prompt)
            check(kind == "permission", f"a late pre-tool-use reopened an answered question: {kind}")

    if failures:
        print(f"FAIL: {len(failures)} CLI registry behavior assertion(s) failed")
        for failure in failures:
            print(f"- {failure}")
        return 1

    print("PASS: CLI registry validates and dispatches before lazily acquiring one typed client")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
