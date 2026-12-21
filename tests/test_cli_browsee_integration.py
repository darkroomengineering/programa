#!/usr/bin/env python3
"""`programa browsee` registers browsee with Claude Code, Codex and Antigravity and serves as their
MCP server.

`install-mcp` adds a `browsee` stdio server that runs `programa browsee mcp` (Codex and Antigravity
with the shared `programa` session); `uninstall-mcp` removes it, and nothing changes without consent.
`browsee mcp` becomes `browsee-mcp --session programa-<surface id>` inside a pane. When
browsee's socket does not answer it starts browsee with `open -g -b com.darkroom.browsee`,
waits for the socket, and fails with a clear error if it never answers. Nothing but the
helper ever writes to stdout, which is the agent's MCP channel.

With a pane's own session, `programa-<surface id>`, `browsee mcp` first asks Programa's socket for
a trusted-pane key (`browsee.trust_key`) and hands it to the helper on a pipe named by
`--trust-key-fd`, never in argv or the environment. A shared session such as `programa` gets no
key, even inside a pane. The helper acts as the pane Programa's reply names, the session browsee
bound the key to. Any refusal, malformed reply or silence starts the helper without it.

When HOME is so long that browsee's socket path does not fit the 104-byte sun_path, browsee
keeps its socket under a hashed name in its fallback folder, and any socket answering there
counts as browsee running.

Runs a copy of the built Debug CLI under a temporary HOME with fake `claude`, `codex`, `agy`,
`browsee-mcp` and `open` (PROGRAMA_BROWSEE_OPEN_FOR_TESTING), a private fallback folder
(PROGRAMA_BROWSEE_SOCKET_FOLDER_FOR_TESTING) and a fake Programa socket. No app, no real browsee
and no real agent are involved.
"""

from __future__ import annotations

import json
import os
import shutil
import socket
import stat
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path

CLI_PATH = os.environ.get("PROGRAMA_CLI_BIN", "")
STRIPPED_ENV = (
    "PROGRAMA_WORKSPACE_ID", "PROGRAMA_SURFACE_ID", "PROGRAMA_PANEL_ID", "PROGRAMA_TAB_ID",
    "PROGRAMA_SOCKET", "PROGRAMA_SOCKET_PATH", "PROGRAMA_SOCKET_PASSWORD", "CLAUDE_CONFIG_DIR",
    "CODEX_HOME", "ANTIGRAVITY_MCP_CONFIG",
)
SURFACE_ID = "0F6C7B52-3D4E-4A1B-9C2D-5E6F7A8B9C0D"
OTHER_SURFACE_ID = "6A1E0C3B-8F2D-4B7A-9E5C-1D2F3A4B5C6D"
KEY = "0123456789abcdef" * 4

# Stands in for `claude mcp`, `codex mcp` and `agy mcp`. Claude Code keeps user-scope servers under
# `mcpServers` in `$CLAUDE_CONFIG_DIR/.claude.json` or `~/.claude.json`, and Antigravity in
# `~/.gemini/config/mcp_config.json`, where its `mcp add` also updates an existing entry; the fake
# Codex keeps them in its state folder and answers `mcp get --json` with the entry as `transport`.
# The fake Claude refuses `mcp get`: the real one health-checks the server, which would start browsee.
FAKE_CLIENT = """#!__PYTHON__
import json, os, sys
name = os.path.basename(sys.argv[0])
state = os.path.join(os.environ["FAKE_STATE"], name)
os.makedirs(state, exist_ok=True)
args = sys.argv[1:]
with open(os.path.join(state, "calls.log"), "a") as log:
    log.write(" ".join(args) + "\\n")
if name == "claude":
    path = os.path.join(os.environ.get("CLAUDE_CONFIG_DIR") or os.environ["HOME"], ".claude.json")
elif name == "agy":
    path = os.path.join(os.environ["HOME"], ".gemini", "config", "mcp_config.json")
else:
    path = os.path.join(state, "config.json")
config = json.load(open(path)) if os.path.exists(path) else {}
servers = config.setdefault("mcpServers", {})
if args[:2] == ["mcp", "add"]:
    split = args.index("--")
    server = args[split - 1]
    if server in servers and name != "agy":
        sys.exit("MCP server " + server + " already exists")
    servers[server] = {"type": "stdio", "command": args[split + 1], "args": args[split + 2:], "env": {}}
elif args[:2] == ["mcp", "remove"]:
    if servers.pop(args[-1], None) is None:
        sys.exit("No MCP server named " + args[-1])
elif args == ["mcp", "list", "--json"] and name == "codex":
    print(json.dumps([{"name": key, "enabled": True, "transport": entry} for key, entry in servers.items()]))
    sys.exit(0)
elif args[:2] == ["mcp", "get"] and name == "codex":
    if args[2] not in servers:
        sys.exit(1)
    print(json.dumps({"name": args[2], "enabled": True, "transport": servers[args[2]]}))
    sys.exit(0)
else:
    sys.exit(2)
os.makedirs(os.path.dirname(path), exist_ok=True)
with open(path, "w") as out:
    json.dump(config, out)
""".replace("__PYTHON__", sys.executable)

# Answers `--help` with its usage, as the CLI asks before it passes `--trust-key-fd`. Otherwise
# records argv and any environment line holding the test key (nothing else from the environment),
# and reads a trusted-pane key from the descriptor that `--trust-key-fd` names until EOF, which
# also proves the CLI closed the pipe's write end.
FAKE_HELPER = """#!/bin/sh
if [ "$1" = "--help" ]; then
  echo "Usage: browsee-mcp [--socket PATH] [--session ID]__TRUST_FLAG__"
  exit 0
fi
printf '%s\\n' "$*" > "$FAKE_STATE/helper.log"
env | grep -F "__KEY__" > "$FAKE_STATE/helper-env.log"
fd=""
previous=""
for argument in "$@"; do
  [ "$previous" = "--trust-key-fd" ] && fd="$argument"
  previous="$argument"
done
if [ -n "$fd" ]; then
  cat <&"$fd" > "$FAKE_STATE/helper-key.log"
fi
echo helper-stdout
""".replace("__KEY__", KEY)

FAKE_OPEN = """#!/bin/sh
printf '%s\\n' "$*" >> "$FAKE_STATE/open.log"
"""


def answer(request: dict, result: dict | None = None, error: dict | None = None) -> str:
    """One v2 response line, without its newline."""
    body = {"ok": True, "result": result or {}} if error is None else {"ok": False, "error": error}
    return json.dumps({"id": request.get("id"), **body})


def issues_key(request: dict) -> str:
    if request.get("method") != "browsee.trust_key":
        return answer(request)
    return answer(request, {"key": KEY, "pane_id": f"programa-{request['params']['surface_id']}"})


class FakePrograma:
    """Programa's socket as far as `browsee mcp` uses it: each request line gets the line
    `reply` returns, and `None` holds the connection without answering."""

    def __init__(self, path: Path, reply) -> None:
        self.reply = reply
        self.requests: list[dict] = []
        self.connections = 0
        self.released = threading.Event()
        self.listener = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.listener.bind(str(path))
        self.listener.listen(8)
        threading.Thread(target=self.serve, daemon=True).start()

    def serve(self) -> None:
        while True:
            try:
                connection, _ = self.listener.accept()
            except OSError:
                return
            self.connections += 1
            threading.Thread(target=self.handle, args=(connection,), daemon=True).start()

    def handle(self, connection: socket.socket) -> None:
        with connection:
            buffer = b""
            while True:
                try:
                    chunk = connection.recv(4096)
                except OSError:
                    return
                if not chunk:
                    return
                buffer += chunk
                while b"\n" in buffer:
                    line, buffer = buffer.split(b"\n", 1)
                    request = json.loads(line)
                    self.requests.append(request)
                    reply = self.reply(request)
                    if reply is None:
                        self.released.wait(30)
                        return
                    connection.sendall(reply.encode() + b"\n")

    def trust_requests(self) -> list[dict]:
        return [request.get("params") for request in self.requests if request.get("method") == "browsee.trust_key"]

    def close(self) -> None:
        self.released.set()
        self.listener.close()


def make_executable(path: Path, text: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text, encoding="utf-8")
    path.chmod(path.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)


class Sandbox:
    def __init__(
        self, root: str, with_browsee: bool = True, long_home: bool = False, legacy_helper: bool = False,
        with_agy: bool = False, helper_takes_key: bool = True,
    ) -> None:
        self.root = Path(root)
        self.home = self.root / ("home-" + "x" * 48 if long_home else "home")
        self.home.mkdir(parents=True)
        bin_dir = self.root / "bundle-bin"
        bin_dir.mkdir()
        self.cli = bin_dir / "programa"
        shutil.copy2(CLI_PATH, self.cli)
        if with_browsee:
            directory = "MacOS" if legacy_helper else "Helpers"
            flag = " [--trust-key-fd FD]" if helper_takes_key else ""
            make_executable(
                self.home / f"Applications/browsee.app/Contents/{directory}/browsee-mcp",
                FAKE_HELPER.replace("__TRUST_FLAG__", flag),
            )
        self.fake_bin = self.root / "fake-bin"
        make_executable(self.fake_bin / "claude", FAKE_CLIENT)
        make_executable(self.fake_bin / "codex", FAKE_CLIENT)
        if with_agy:
            make_executable(self.fake_bin / "agy", FAKE_CLIENT)
        self.opener = self.root / "fake-open"
        make_executable(self.opener, FAKE_OPEN)
        self.state = self.root / "state"
        self.state.mkdir()
        self.fallback = self.root / "fallback"
        self.fallback.mkdir(mode=0o700)
        natural = self.home / "Library/Application Support/browsee/mcp.sock"
        natural.parent.mkdir(parents=True)
        fits = len(str(natural).encode()) < 104
        self.socket_fits = fits
        self.socket_path = natural if fits else self.fallback / "5f1d3c2b9a8e7d6c.sock"
        self.listener: socket.socket | None = None
        self.programa: FakePrograma | None = None

    def calls(self, client: str) -> list[str]:
        log = self.state / client / "calls.log"
        return log.read_text(encoding="utf-8").splitlines() if log.exists() else []

    def config_path(self, client: str) -> Path:
        if client == "claude":
            return self.home / ".claude.json"
        if client == "agy":
            return self.home / ".gemini/config/mcp_config.json"
        return self.state / client / "config.json"

    def servers(self, client: str) -> dict:
        path = self.config_path(client)
        return json.loads(path.read_text(encoding="utf-8")).get("mcpServers", {}) if path.exists() else {}

    def write_servers(self, client: str, servers: dict) -> None:
        path = self.config_path(client)
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(json.dumps({"mcpServers": servers}), encoding="utf-8")

    def registered(self, client: str) -> bool:
        return "browsee" in self.servers(client)

    def log(self, name: str) -> list[str]:
        path = self.state / name
        return path.read_text(encoding="utf-8").splitlines() if path.exists() else []

    def start_browsee(self) -> None:
        listener = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        listener.bind(str(self.socket_path))
        listener.listen(16)
        self.listener = listener

    def start_programa(self, reply) -> FakePrograma:
        self.programa = FakePrograma(self.root / "programa.sock", reply)
        return self.programa

    def close(self) -> None:
        if self.listener is not None:
            self.listener.close()
        if self.programa is not None:
            self.programa.close()

    def run(
        self, *args: str, surface: str | None = None, timeout: int = 60, command: str = "browsee"
    ) -> subprocess.CompletedProcess[str]:
        env = dict(os.environ)
        for key in STRIPPED_ENV:
            env.pop(key, None)
        sock = str(self.root / ("programa.sock" if self.programa is not None else "no-such.sock"))
        env.update(
            HOME=str(self.home), CFFIXED_USER_HOME=str(self.home), FAKE_STATE=str(self.state),
            PATH=f"{self.fake_bin}:/usr/bin:/bin", PROGRAMA_SOCKET=sock, PROGRAMA_SOCKET_PATH=sock,
            PROGRAMA_BROWSEE_OPEN_FOR_TESTING=str(self.opener),
            PROGRAMA_BROWSEE_SOCKET_FOLDER_FOR_TESTING=str(self.fallback),
        )
        if surface is not None:
            env["PROGRAMA_SURFACE_ID"] = surface
        return subprocess.run(
            [str(self.cli), command, *args],
            stdin=subprocess.DEVNULL, capture_output=True, text=True, check=False, timeout=timeout, env=env,
        )


class BrowseeIntegrationTests(unittest.TestCase):
    def setUp(self) -> None:
        self.assertTrue(CLI_PATH and os.access(CLI_PATH, os.X_OK), "PROGRAMA_CLI_BIN must point to the built CLI")
        # Under /tmp: browsee's socket path must fit the 104-byte sun_path.
        self.tmp = tempfile.TemporaryDirectory(prefix="pcli-browsee-", dir="/tmp")
        self.addCleanup(self.tmp.cleanup)

    def sandbox(self, **kwargs: bool) -> Sandbox:
        box = Sandbox(self.tmp.name, **kwargs)
        self.addCleanup(box.close)
        return box

    def assertOK(self, proc: subprocess.CompletedProcess[str]) -> None:
        self.assertEqual(proc.returncode, 0, f"stdout={proc.stdout!r} stderr={proc.stderr!r}")

    def test_install_registers_browsee_with_both_clients_and_uninstall_removes_it(self) -> None:
        box = self.sandbox()
        proc = box.run("install-mcp", "--yes")
        self.assertOK(proc)
        server = f"{box.cli} browsee mcp"
        self.assertIn(f"mcp add --scope user --transport stdio browsee -- {server}", box.calls("claude"))
        self.assertIn(f"mcp add browsee -- {server} --session programa", box.calls("codex"))
        self.assertTrue(box.registered("claude") and box.registered("codex"))
        self.assertIn("Let other apps control my tabs", proc.stdout)

        again = box.run("install-mcp", "--yes")
        self.assertOK(again)
        self.assertIn("already registered, skipping", again.stdout)
        self.assertEqual(sum(call.startswith("mcp add") for call in box.calls("claude")), 1)

        removed = box.run("uninstall-mcp", "-y")
        self.assertOK(removed)
        self.assertIn("mcp remove --scope user browsee", box.calls("claude"))
        self.assertIn("mcp remove browsee", box.calls("codex"))
        self.assertFalse(box.registered("claude") or box.registered("codex"))
        self.assertEqual(box.log("open.log"), [], "registering must never start browsee")
        self.assertFalse(any(call.startswith("mcp get") for call in box.calls("claude")))

    def test_install_replaces_a_registration_that_runs_something_else(self) -> None:
        box = self.sandbox()
        stale_claude = "/Applications/browsee.app/Contents/MacOS/browsee-mcp"
        box.write_servers("claude", {
            "browsee": {"type": "stdio", "command": stale_claude, "args": [], "env": {}},
            "other": {"type": "http", "url": "https://example.test/mcp"},
        })
        # Our own command, but with an environment of its own.
        codex_args = ["browsee", "mcp", "--session", "programa"]
        box.write_servers("codex", {
            "browsee": {"type": "stdio", "command": str(box.cli), "args": codex_args, "env": {"X": "1"}},
        })
        server = f"{box.cli} browsee mcp"

        status = box.run("status")
        self.assertOK(status)
        self.assertIn(f"browsee registered, but runs {stale_claude}; run install-mcp to update it", status.stdout)

        proc = box.run("install-mcp", "--yes")
        self.assertOK(proc)
        self.assertIn(f"Claude Code: replace browsee: {stale_claude} -> {server}", proc.stdout)
        self.assertIn(
            f"Codex: replace browsee: {server} --session programa (with its own environment) -> {server} --session programa",
            proc.stdout,
        )
        self.assertEqual(
            box.calls("claude"),
            ["mcp remove --scope user browsee", f"mcp add --scope user --transport stdio browsee -- {server}"],
        )
        self.assertEqual(box.servers("claude")["browsee"]["command"], str(box.cli))
        self.assertEqual(box.servers("claude")["browsee"]["args"], ["browsee", "mcp"])
        self.assertIn("other", box.servers("claude"), "other servers stay")
        self.assertEqual(box.servers("codex")["browsee"]["env"], {})
        self.assertIn("mcp remove browsee", box.calls("codex"))

        again = box.run("install-mcp")
        self.assertOK(again)
        self.assertIn("Nothing to do.", again.stdout, "an up-to-date entry needs no consent and no change")
        self.assertIn(f"browsee registered\n", box.run("status").stdout)

    def test_without_consent_nothing_is_registered(self) -> None:
        box = self.sandbox()
        proc = box.run("install-mcp")
        self.assertOK(proc)
        self.assertIn("Aborted", proc.stdout)
        self.assertFalse(any(call.startswith("mcp add") for call in box.calls("claude") + box.calls("codex")))

    @unittest.skipIf(Path("/Applications/browsee.app").exists(), "a real browsee is installed on this machine")
    def test_install_without_browsee_fails_and_registers_nothing(self) -> None:
        box = self.sandbox(with_browsee=False)
        proc = box.run("install-mcp", "--yes")
        self.assertNotEqual(proc.returncode, 0)
        self.assertIn("browsee not found", proc.stderr)
        self.assertEqual(box.calls("claude") + box.calls("codex"), [])

    def test_mcp_in_a_pane_runs_the_helper_with_the_pane_session(self) -> None:
        box = self.sandbox()
        box.start_browsee()
        proc = box.run("mcp", surface=SURFACE_ID)
        self.assertOK(proc)
        self.assertEqual(proc.stdout, "helper-stdout\n", "only the helper may write to stdout")
        self.assertEqual(box.log("helper.log"), [f"--session programa-{SURFACE_ID}"])
        self.assertEqual(box.log("open.log"), [], "a running browsee is not launched again")

    def test_mcp_runs_the_helper_in_a_legacy_browsee_bundle(self) -> None:
        box = self.sandbox(legacy_helper=True)
        box.start_browsee()
        proc = box.run("mcp")
        self.assertOK(proc)
        self.assertEqual(box.log("helper.log"), ["--session programa"])

    def test_mcp_outside_a_pane_or_with_a_session_uses_that_session(self) -> None:
        box = self.sandbox()
        box.start_browsee()
        for args, surface, expected in [
            ((), None, "programa"),
            (("--session", "programa"), SURFACE_ID, "programa"),
            ((), "bad id/with slash", "programa"),
        ]:
            with self.subTest(args=args, surface=surface):
                proc = box.run("mcp", *args, surface=surface)
                self.assertOK(proc)
                self.assertEqual(box.log("helper.log"), [f"--session {expected}"])

    def test_mcp_starts_a_closed_browsee_in_the_background_and_waits_for_it(self) -> None:
        for long_home in (False, True):
            with self.subTest(long_home=long_home):
                self.check_launch_then_handoff(long_home)

    def check_launch_then_handoff(self, long_home: bool) -> None:
        tmp = tempfile.TemporaryDirectory(prefix="pcli-browsee-", dir="/tmp")
        self.addCleanup(tmp.cleanup)
        box = Sandbox(tmp.name, long_home=long_home)
        self.addCleanup(box.close)
        self.assertEqual(box.socket_fits, not long_home, "the long HOME must push the socket past sun_path")
        open_log = box.state / "open.log"

        def browsee_starts_when_opened() -> None:
            deadline = time.monotonic() + 30
            while not open_log.exists() and time.monotonic() < deadline:
                time.sleep(0.05)
            time.sleep(0.5)
            box.start_browsee()

        starter = threading.Thread(target=browsee_starts_when_opened, daemon=True)
        starter.start()
        proc = box.run("mcp", surface=SURFACE_ID)
        starter.join()
        self.assertOK(proc)
        self.assertEqual(box.log("open.log"), ["-g -b com.darkroom.browsee"])
        self.assertEqual(proc.stdout, "helper-stdout\n")
        self.assertEqual(box.log("helper.log"), [f"--session programa-{SURFACE_ID}"])

    def test_mcp_with_a_long_home_finds_a_running_browsee_in_the_fallback_folder(self) -> None:
        box = self.sandbox(long_home=True)
        self.assertFalse(box.socket_fits)
        (box.fallback / "stale.sock").touch()
        box.start_browsee()
        proc = box.run("mcp", surface=SURFACE_ID)
        self.assertOK(proc)
        self.assertEqual(box.log("open.log"), [], "a running browsee is not launched again")
        self.assertEqual(box.log("helper.log"), [f"--session programa-{SURFACE_ID}"])

    def test_discovery_status_is_json_and_does_not_launch_or_register_apps(self) -> None:
        box = self.sandbox()
        proc = box.run("status", "--json", command="apps")
        self.assertOK(proc)
        report = json.loads(proc.stdout)
        self.assertEqual(report["contract"], 1)
        self.assertEqual([app["app"] for app in report["apps"]], ["browsee", "mesinyer", "notetaker"])
        for app in report["apps"]:
            self.assertIsInstance(app["present"], bool)
            self.assertIsInstance(app["running"], bool)
            self.assertIn(app["access"], {"unknown", "allowed", "denied", "disabled"})
        notetaker = report["apps"][2]
        self.assertEqual(notetaker["bundle_id"], "engineering.darkroom.NoteTaker")
        self.assertEqual(notetaker["access"], "unknown")
        self.assertEqual(notetaker["capabilities"], [])
        self.assertEqual(box.log("open.log"), [])
        self.assertEqual(box.calls("claude") + box.calls("codex"), [])

    def test_notetaker_identity_has_no_agent_mcp_route(self) -> None:
        box = self.sandbox()
        proc = box.run("mcp", "notetaker", "--session", f"programa-{SURFACE_ID}", command="apps")
        self.assertNotEqual(proc.returncode, 0)
        self.assertIn("Usage: programa apps mcp <browsee|mesinyer>", proc.stderr)
        self.assertEqual(box.log("open.log"), [])

    def test_agent_configs_keep_owned_browser_surface_and_preserve_custom_servers(self) -> None:
        box = self.sandbox()
        args = ["apps", "mcp", "browsee", "--session", f"programa-{SURFACE_ID}"]
        proc = box.run("agent-config", "claude", surface=SURFACE_ID, command="apps")
        self.assertOK(proc)
        self.assertEqual(json.loads(proc.stdout)["mcpServers"]["browsee"]["args"], args)
        proc = box.run("agent-config", "codex", surface=SURFACE_ID, command="apps")
        self.assertOK(proc)
        self.assertIn(f"args = {json.dumps(args, separators=(',', ':'))}", proc.stdout)

        custom = {"type": "stdio", "command": "/custom/browsee", "args": [], "env": {}}
        box.write_servers("claude", {"browsee": custom})
        box.write_servers("codex", {"browsee": custom})
        for client in ("claude", "codex"):
            proc = box.run("agent-config", client, surface=SURFACE_ID, command="apps")
            self.assertOK(proc)
            self.assertNotIn("browsee", proc.stdout)
            self.assertEqual(box.servers(client)["browsee"], custom)

    def test_codex_scopes_the_direct_helper_without_changing_its_registration(self) -> None:
        box = self.sandbox()
        helper = str(box.home / "Applications/browsee.app/Contents/Helpers/browsee-mcp")
        direct = {"type": "stdio", "command": helper, "args": [], "env": {}}
        for overrides in ({}, {"args": ["--session", "custom"]}, {"env": {"CUSTOM": "1"}},
                          {"env_vars": ["CUSTOM"]}, {"cwd": str(box.home)}):
            with self.subTest(overrides=overrides):
                registration = {**direct, **overrides}
                box.write_servers("codex", {"browsee": registration})
                proc = box.run("agent-config", "codex", surface=SURFACE_ID, command="apps")
                self.assertOK(proc)
                if overrides:
                    self.assertNotIn("mcp_servers.browsee", proc.stdout)
                else:
                    self.assertIn(f'mcp_servers.browsee.args=["--session","programa-{SURFACE_ID}"]', proc.stdout.splitlines())
                    self.assertNotIn("mcp_servers.browsee.command", proc.stdout)
                self.assertEqual(box.servers("codex")["browsee"], registration)

    def test_explicit_browsee_surface_is_reused_after_endpoint_restart(self) -> None:
        box = self.sandbox()
        box.start_browsee()
        supplied = f"programa-{SURFACE_ID}"
        for attempt in range(2):
            with self.subTest(attempt=attempt):
                proc = box.run("mcp", "browsee", "--session", supplied, command="apps")
                self.assertOK(proc)
                self.assertEqual(box.log("helper.log"), [f"--session {supplied}"])
                box.close()
                box.socket_path.unlink()
                box.start_browsee()

    def test_mcp_fails_clearly_when_browsee_never_starts(self) -> None:
        box = self.sandbox()
        started = time.monotonic()
        proc = box.run("mcp")
        self.assertNotEqual(proc.returncode, 0)
        self.assertLess(time.monotonic() - started, 30)
        self.assertEqual(box.log("open.log"), ["-g -b com.darkroom.browsee"])
        self.assertIn("browsee did not start", proc.stderr)
        self.assertEqual(proc.stdout, "")
        self.assertEqual(box.log("helper.log"), [], "the helper must not run without browsee")

    def test_status_reports_the_app_whether_it_runs_and_each_registration(self) -> None:
        box = self.sandbox()
        proc = box.run("status")
        self.assertOK(proc)
        self.assertIn(f"browsee: {box.home}/Applications/browsee.app", proc.stdout)
        self.assertIn("Running: no", proc.stdout)
        self.assertIn("Claude Code:", proc.stdout)
        self.assertIn("browsee not registered", proc.stdout)

        box.start_browsee()
        self.assertOK(box.run("install-mcp", "--yes"))
        proc = box.run("status")
        self.assertIn("Running: yes", proc.stdout)
        self.assertNotIn("browsee not registered", proc.stdout)
        self.assertEqual(box.log("open.log"), [], "status must never start browsee")

    def test_install_registers_browsee_with_antigravity_in_its_global_config(self) -> None:
        box = self.sandbox(with_agy=True)
        proc = box.run("install-mcp", "--yes")
        self.assertOK(proc)
        server = f"{box.cli} browsee mcp --session programa"
        self.assertIn(f"mcp add browsee -- {server}", box.calls("agy"))
        entry = box.servers("agy")["browsee"]
        self.assertEqual([entry["command"], *entry["args"]], server.split(" "))
        self.assertIn(f"Antigravity: {box.fake_bin / 'agy'}: browsee registered\n", box.run("status").stdout)

        again = box.run("install-mcp")
        self.assertOK(again)
        self.assertIn("Antigravity: browsee already registered, skipping", again.stdout)
        self.assertIn("Nothing to do.", again.stdout)

        removed = box.run("uninstall-mcp", "--yes")
        self.assertOK(removed)
        self.assertIn("mcp remove browsee", box.calls("agy"))
        self.assertFalse(box.registered("agy"))
        self.assertEqual(box.log("open.log"), [], "registering must never start browsee")

    def assertAskingHelper(self, box: Sandbox, proc: subprocess.CompletedProcess[str], session: str, reason: str) -> None:
        self.assertOK(proc)
        self.assertEqual(proc.stdout, "helper-stdout\n", "only the helper may write to stdout")
        self.assertEqual(box.log("helper.log"), [f"--session {session}"])
        self.assertFalse((box.state / "helper-key.log").exists())
        self.assertIn(f"Browsee will ask before this agent acts (no trusted-pane key: {reason}).", proc.stderr)

    def test_mcp_in_a_pane_hands_programas_key_to_the_helper_on_a_pipe(self) -> None:
        box = self.sandbox()
        box.start_browsee()
        programa = box.start_programa(issues_key)
        proc = box.run("mcp", surface=SURFACE_ID, timeout=30)
        self.assertOK(proc)
        self.assertEqual(proc.stdout, "helper-stdout\n", "only the helper may write to stdout")
        self.assertEqual(programa.trust_requests(), [{"surface_id": SURFACE_ID}])
        argv = box.log("helper.log")[0].split(" ")
        self.assertEqual(argv[:3], ["--session", f"programa-{SURFACE_ID}", "--trust-key-fd"])
        self.assertEqual(len(argv), 4)
        self.assertGreaterEqual(int(argv[3]), 3)
        self.assertEqual((box.state / "helper-key.log").read_text(encoding="utf-8"), KEY + "\n")
        for name, text in [
            ("argv", "\n".join(box.log("helper.log"))), ("environment", "\n".join(box.log("helper-env.log"))),
            ("stdout", proc.stdout), ("stderr", proc.stderr),
        ]:
            self.assertNotIn(KEY, text, f"the key must not reach the helper's {name}")
        self.assertNotIn("trusted-pane key", proc.stderr)

    def test_only_a_panes_own_session_asks_programa_for_a_key(self) -> None:
        box = self.sandbox()
        box.start_browsee()
        programa = box.start_programa(issues_key)
        session = f"programa-{OTHER_SURFACE_ID}"
        proc = box.run("mcp", "browsee", "--session", session, surface=SURFACE_ID, command="apps", timeout=30)
        self.assertOK(proc)
        self.assertEqual(programa.trust_requests(), [{"surface_id": OTHER_SURFACE_ID}])
        self.assertEqual(box.log("helper.log")[0].split(" ")[:3], ["--session", session, "--trust-key-fd"])
        self.assertEqual((box.state / "helper-key.log").read_text(encoding="utf-8"), KEY + "\n")

        # The shared session that `install-mcp` registers for Codex and Antigravity asks as usual,
        # even inside a pane: browsee would refuse a pane's key for it.
        (box.state / "helper-key.log").unlink()
        proc = box.run("mcp", "--session", "programa", surface=SURFACE_ID, timeout=30)
        self.assertOK(proc)
        self.assertEqual(programa.trust_requests(), [{"surface_id": OTHER_SURFACE_ID}], "no key for a shared session")
        self.assertEqual(box.log("helper.log"), ["--session programa"])
        self.assertFalse((box.state / "helper-key.log").exists())
        self.assertNotIn("trusted-pane key", proc.stderr)

    def test_the_helper_acts_as_the_pane_programa_named(self) -> None:
        """Programa answers for a restored pane under its current id, which browsee binds the key to,
        while the agent's session still carries the id the pane had before the restore."""
        box = self.sandbox()
        box.start_browsee()
        current = f"programa-{OTHER_SURFACE_ID}"
        programa = box.start_programa(
            lambda request: answer(request, {"key": KEY, "pane_id": current})
            if request.get("method") == "browsee.trust_key" else answer(request)
        )
        proc = box.run("mcp", surface=SURFACE_ID, timeout=30)
        self.assertOK(proc)
        self.assertEqual(programa.trust_requests(), [{"surface_id": SURFACE_ID}])
        self.assertEqual(box.log("helper.log")[0].split(" ")[:3], ["--session", current, "--trust-key-fd"])
        self.assertEqual((box.state / "helper-key.log").read_text(encoding="utf-8"), KEY + "\n")

    def test_every_refusal_starts_the_asking_helper_and_never_echoes_the_reply(self) -> None:
        box = self.sandbox()
        box.start_browsee()
        failures = [
            ({"code": "unavailable", "message": "Browsee issued no key: disabled", "data": {"reason": "disabled"}}, "unavailable, disabled"),
            (
                {
                    "code": "unavailable",
                    "message": "Programa vouches for panes only with Socket Control set to Programa processes only: socket_mode",
                    "data": {"reason": "socket_mode"},
                },
                "unavailable, socket_mode",
            ),
            ({"code": "permission_denied", "message": "Only a process running in that terminal can get a Browsee key for it"}, "permission_denied"),
            ({"code": "not_found", "message": "Terminal not found"}, "not_found"),
            ({"code": "method_not_found", "message": "Unknown method"}, "method_not_found"),
            ({"code": "unavailable", "message": f"leaked {KEY}"}, "unavailable"),
        ]
        replies = [
            (lambda request, error=error: answer(request, error=error) if request.get("method") == "browsee.trust_key" else answer(request), reason)
            for error, reason in failures
        ] + [
            (lambda request: answer(request, {"key": "zz" * 32, "pane_id": f"programa-{SURFACE_ID}"}), "malformed_reply"),
            (lambda request: answer(request, {"pane_id": f"programa-{SURFACE_ID}"}), "malformed_reply"),
            (lambda request: answer(request, {"key": KEY}), "malformed_reply"),
            (lambda request: answer(request, {"key": KEY, "pane_id": "programa"}), "malformed_reply"),
            (lambda request: answer(request, {"key": KEY, "pane_id": f"programa-{SURFACE_ID} --session x"}), "malformed_reply"),
            (lambda request: f"ERROR: Access denied {KEY}", "error"),
            (lambda request: f"not json {KEY}", "error"),
        ]
        for reply, reason in replies:
            with self.subTest(reason=reason):
                (box.state / "helper-key.log").unlink(missing_ok=True)
                box.close()
                box.socket_path.unlink()
                box.start_browsee()
                box.programa = None
                (box.root / "programa.sock").unlink(missing_ok=True)
                box.start_programa(reply)
                proc = box.run("mcp", surface=SURFACE_ID, timeout=30)
                self.assertAskingHelper(box, proc, f"programa-{SURFACE_ID}", reason)
                self.assertNotIn(KEY, proc.stderr, "a reply is never echoed")

    def test_a_silent_programa_costs_at_most_the_wait(self) -> None:
        box = self.sandbox()
        box.start_browsee()
        box.start_programa(lambda request: None)
        started = time.monotonic()
        proc = box.run("mcp", surface=SURFACE_ID, timeout=30)
        self.assertLess(time.monotonic() - started, 8, "the wait is 1.5 seconds, well inside Codex's 10 s startup")
        self.assertAskingHelper(box, proc, f"programa-{SURFACE_ID}", "timeout")

    def test_without_programas_socket_the_asking_helper_starts(self) -> None:
        box = self.sandbox()
        box.start_browsee()
        proc = box.run("mcp", surface=SURFACE_ID)
        self.assertAskingHelper(box, proc, f"programa-{SURFACE_ID}", "programa_unreachable")

    def test_a_helper_without_the_key_flag_never_gets_one(self) -> None:
        box = self.sandbox(helper_takes_key=False)
        box.start_browsee()
        programa = box.start_programa(issues_key)
        proc = box.run("mcp", surface=SURFACE_ID)
        self.assertAskingHelper(box, proc, f"programa-{SURFACE_ID}", "helper_too_old")
        self.assertEqual(programa.connections, 0, "no key is requested for a helper that cannot take it")

    def test_outside_a_pane_programa_is_never_asked(self) -> None:
        box = self.sandbox()
        box.start_browsee()
        programa = box.start_programa(issues_key)
        proc = box.run("mcp")
        self.assertOK(proc)
        self.assertEqual(box.log("helper.log"), ["--session programa"])
        self.assertEqual(programa.connections, 0)
        self.assertNotIn("trusted-pane key", proc.stderr)

    def test_rpc_never_prints_a_trust_key(self) -> None:
        box = self.sandbox()
        programa = box.start_programa(issues_key)
        proc = box.run("browsee.trust_key", json.dumps({"surface_id": SURFACE_ID}), command="rpc", surface=SURFACE_ID)
        self.assertNotEqual(proc.returncode, 0)
        self.assertNotIn(KEY, proc.stdout + proc.stderr)
        self.assertIn("run programa browsee mcp instead", proc.stderr)
        self.assertEqual(programa.trust_requests(), [])


if __name__ == "__main__":
    unittest.main(verbosity=2)
