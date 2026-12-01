#!/usr/bin/env python3
"""Regression: `programa codex install-integration` / `uninstall-integration` (#139).

Runs entirely against the CLI binary with no app/socket involved — the `codex`
command branch is dispatched before any socket connection is opened. Exercises:
- Fresh install: writes all five lifecycle hook events into hooks.json, and
  config.toml gains one marker-delimited block holding the hook trust tables.
- Idempotency: a second install run makes no further changes.
- Preservation: unrelated user hooks and other event keys are left alone; a
  stale programa entry is replaced (not duplicated) on reinstall.
- Uninstall: programa entries are removed, user hooks and unrelated event
  keys survive, emptied event keys are dropped, and config.toml's
  Programa block is removed.
- Declining the confirmation prompt leaves the files untouched.
"""

import json
import os
import subprocess
import sys
import tempfile
from pathlib import Path
from typing import List, Optional

sys.path.insert(0, str(Path(__file__).parent))
from v2_support import must as _must
from v2_support import find_cli_binary as _find_cli_binary
from v2_support import hooks_commands as _hooks_commands


CODEX_HOOK_MARKER = "programa codex-hook"
EXPECTED_EVENTS = [
    "SessionStart",
    "UserPromptSubmit",
    "Stop",
    "PermissionRequest",
    "PostToolUse",
    "SessionEnd",
]
# The unguarded form older installs wrote. Ownership is an exact match on a known command, so
# only this form (not an arbitrary `programa codex-hook <anything>` line) is replaced on reinstall.
STALE_SESSION_START_COMMAND = f"{CODEX_HOOK_MARKER} session-start"
STALE_STOP_COMMAND = f"{CODEX_HOOK_MARKER} stop"


def _run(
    cli: str,
    args: List[str],
    codex_home: str,
    input_text: Optional[str] = None,
) -> subprocess.CompletedProcess:
    env = os.environ.copy()
    for var in ("PROGRAMA_WORKSPACE_ID", "PROGRAMA_SURFACE_ID", "PROGRAMA_PANEL_ID", "PROGRAMA_TAB_ID"):
        env.pop(var, None)
    # The Codex skill lands under $HOME/.agents/skills: point HOME (and
    # CFFIXED_USER_HOME, which Foundation's home lookup honors) at the temp dir so
    # a run never writes into the developer's real home.
    env.update(CODEX_HOME=codex_home, HOME=codex_home, CFFIXED_USER_HOME=codex_home)
    return subprocess.run(
        [cli] + args,
        capture_output=True,
        text=True,
        check=False,
        env=env,
        input=input_text,
    )


def _merged(proc: subprocess.CompletedProcess) -> str:
    return f"{proc.stdout}\n{proc.stderr}".strip()


def test_fresh_install(cli: str) -> None:
    with tempfile.TemporaryDirectory() as codex_home:
        proc = _run(cli, ["codex", "install-integration", "--yes"], codex_home)
        _must(proc.returncode == 0, f"install-integration should exit 0: {_merged(proc)}")

        hooks_path = Path(codex_home) / "hooks.json"
        _must(hooks_path.exists(), f"hooks.json should be created at {hooks_path}")

        data = json.loads(hooks_path.read_text(encoding="utf-8"))
        hooks = data.get("hooks", {})
        for event in EXPECTED_EVENTS:
            commands = _hooks_commands(hooks, event)
            _must(len(commands) >= 1, f"expected at least one hook for {event}, got: {hooks.get(event)}")
            _must(
                any(CODEX_HOOK_MARKER in cmd for cmd in commands),
                f"expected a '{CODEX_HOOK_MARKER}' command for {event}, got: {commands}",
            )

        config_path = Path(codex_home) / "config.toml"
        _must(config_path.exists(), f"config.toml should be created at {config_path}")
        config_text = config_path.read_text(encoding="utf-8")
        _must(
            "# BEGIN programa (managed by Programa, do not edit)" in config_text
            and "# END programa" in config_text,
            f"config.toml should gain the Programa block, got: {config_text!r}",
        )

        print("  PASS: fresh install writes all five lifecycle hook events and the config.toml block")


def test_idempotent_reinstall(cli: str) -> None:
    with tempfile.TemporaryDirectory() as codex_home:
        proc = _run(cli, ["codex", "install-integration", "--yes"], codex_home)
        _must(proc.returncode == 0, f"first install should exit 0: {_merged(proc)}")

        hooks_path = Path(codex_home) / "hooks.json"
        config_path = Path(codex_home) / "config.toml"
        hooks_before = hooks_path.read_bytes()
        config_before = config_path.read_bytes()

        proc2 = _run(cli, ["codex", "install-integration", "--yes"], codex_home)
        _must(proc2.returncode == 0, f"second install should exit 0: {_merged(proc2)}")

        hooks_after = hooks_path.read_bytes()
        config_after = config_path.read_bytes()
        _must(hooks_before == hooks_after, "reinstalling should not change hooks.json bytes")
        _must(config_before == config_after, "reinstalling should not change config.toml bytes")

        print("  PASS: reinstall is idempotent (byte-identical)")


def test_reinstall_moves_foreign_tables_out_of_block(cli: str) -> None:
    """Codex appends its own tables at the end of config.toml, which can land inside
    Programa's block. A reinstall must keep them, move them out, and still succeed."""
    with tempfile.TemporaryDirectory() as codex_home:
        proc = _run(cli, ["codex", "install-integration", "--yes"], codex_home)
        _must(proc.returncode == 0, f"first install should exit 0: {_merged(proc)}")
        config_path = Path(codex_home) / "config.toml"
        foreign = '[mcp_servers.other]\ncommand = "/usr/bin/true"\n'
        text = config_path.read_text(encoding="utf-8")
        _must("# END programa" in text, f"expected the Programa block: {text!r}")
        config_path.write_text(text.replace("# END programa", f"\n{foreign}# END programa"), encoding="utf-8")

        proc2 = _run(cli, ["codex", "install-integration", "--yes"], codex_home)
        _must(proc2.returncode == 0, f"reinstall with a foreign table in the block should exit 0: {_merged(proc2)}")
        after = config_path.read_text(encoding="utf-8")
        _must(after.count("[mcp_servers.other]") == 1, f"the foreign table should survive once: {after!r}")
        _must(
            after.index("[mcp_servers.other]") > after.index("# END programa"),
            f"the foreign table should move after the Programa block: {after!r}",
        )
        print("  PASS: reinstall keeps foreign tables and moves them out of the Programa block")


def test_preserves_user_hooks_and_replaces_stale_entry(cli: str) -> None:
    with tempfile.TemporaryDirectory() as codex_home:
        hooks_path = Path(codex_home) / "hooks.json"
        seed = {
            "hooks": {
                "PostToolUse": [
                    {
                        "hooks": [{"type": "command", "command": "echo user-post-tool-hook"}],
                    }
                ],
                "SessionStart": [
                    {
                        "hooks": [{"type": "command", "command": "echo my-custom-start-hook"}],
                    },
                    {
                        "hooks": [{"type": "command", "command": STALE_SESSION_START_COMMAND}],
                    },
                ],
                "Stop": [
                    {
                        "hooks": [{"type": "command", "command": STALE_STOP_COMMAND}],
                    }
                ],
            }
        }
        hooks_path.write_text(json.dumps(seed, indent=2), encoding="utf-8")

        proc = _run(cli, ["codex", "install-integration", "--yes"], codex_home)
        _must(proc.returncode == 0, f"install should exit 0: {_merged(proc)}")

        data = json.loads(hooks_path.read_text(encoding="utf-8"))
        hooks = data.get("hooks", {})

        # PostToolUse: the user's hook kept verbatim, Programa's appended beside it.
        post_tool_commands = _hooks_commands(hooks, "PostToolUse")
        _must(
            post_tool_commands[:1] == ["echo user-post-tool-hook"]
            and sum(CODEX_HOOK_MARKER in cmd for cmd in post_tool_commands) == 1
            and len(post_tool_commands) == 2,
            f"PostToolUse should keep the user hook and add one programa hook, got: {post_tool_commands}",
        )

        # SessionStart: user's custom hook preserved, stale programa entry replaced
        # (exactly one programa group remains, with the new guard-form command).
        session_start_groups = hooks.get("SessionStart", [])
        user_groups = [
            g for g in session_start_groups
            if not all(CODEX_HOOK_MARKER in h.get("command", "") for h in g.get("hooks", []))
        ]
        programa_groups = [
            g for g in session_start_groups
            if all(CODEX_HOOK_MARKER in h.get("command", "") for h in g.get("hooks", []))
        ]
        _must(len(user_groups) == 1, f"expected 1 preserved user SessionStart group, got: {user_groups}")
        _must(
            user_groups[0]["hooks"][0]["command"] == "echo my-custom-start-hook",
            f"user SessionStart hook should be untouched, got: {user_groups[0]}",
        )
        _must(len(programa_groups) == 1, f"expected exactly 1 programa SessionStart group, got: {programa_groups}")
        _must(
            programa_groups[0]["hooks"][0]["command"] != STALE_SESSION_START_COMMAND,
            f"stale programa SessionStart entry should be replaced, got: {programa_groups[0]}",
        )

        # Stop: exactly one programa entry, stale one replaced.
        stop_commands = _hooks_commands(hooks, "Stop")
        _must(len(stop_commands) == 1, f"expected exactly 1 Stop hook command, got: {stop_commands}")
        _must(CODEX_HOOK_MARKER in stop_commands[0], f"Stop hook should be a programa hook, got: {stop_commands}")
        _must(stop_commands[0] != STALE_STOP_COMMAND, f"stale Stop command should be replaced, got: {stop_commands}")

        print("  PASS: install preserves user hooks and replaces stale programa entries")

        # Uninstall from this same seeded+installed state.
        proc_uninstall = _run(cli, ["codex", "uninstall-integration", "--yes"], codex_home)
        _must(proc_uninstall.returncode == 0, f"uninstall should exit 0: {_merged(proc_uninstall)}")

        data_after = json.loads(hooks_path.read_text(encoding="utf-8"))
        hooks_after = data_after.get("hooks", {})

        # User hooks survive uninstall.
        post_tool_after = _hooks_commands(hooks_after, "PostToolUse")
        _must(
            post_tool_after == ["echo user-post-tool-hook"],
            f"PostToolUse should survive uninstall, got: {post_tool_after}",
        )
        session_start_after = hooks_after.get("SessionStart", [])
        _must(
            len(session_start_after) == 1
            and session_start_after[0]["hooks"][0]["command"] == "echo my-custom-start-hook",
            f"user SessionStart hook should survive uninstall, got: {session_start_after}",
        )

        # Programa-only events are fully removed (empty key dropped).
        _must("Stop" not in hooks_after, f"emptied Stop key should be removed after uninstall, got: {hooks_after}")
        for event in EXPECTED_EVENTS:
            if event == "SessionStart":
                continue
            _must(
                not any(CODEX_HOOK_MARKER in cmd for cmd in _hooks_commands(hooks_after, event)),
                f"no programa hooks should remain for {event} after uninstall: {hooks_after.get(event)}",
            )
        _must(
            not any(CODEX_HOOK_MARKER in h.get("command", "") for g in session_start_after for h in g.get("hooks", [])),
            f"no programa hooks should remain in SessionStart after uninstall: {session_start_after}",
        )

        config_path = Path(codex_home) / "config.toml"
        config_after = config_path.read_text(encoding="utf-8") if config_path.exists() else ""
        _must(
            "programa" not in config_after,
            f"config.toml Programa block should be removed after uninstall, got: {config_after!r}",
        )

        print("  PASS: uninstall removes programa entries, preserves user hooks, drops empty keys, and config.toml block")


def test_decline_confirmation_leaves_file_untouched(cli: str) -> None:
    with tempfile.TemporaryDirectory() as codex_home:
        hooks_path = Path(codex_home) / "hooks.json"
        _must(not hooks_path.exists(), "hooks.json should not pre-exist for this test")

        proc = _run(cli, ["codex", "install-integration"], codex_home, input_text="n\n")

        if proc.returncode == 0:
            _must(
                not hooks_path.exists(),
                f"declining confirmation with exit 0 must leave hooks.json untouched, but it was created: {_merged(proc)}",
            )
        # A non-zero exit code is also an acceptable "clean abort" outcome.

        print("  PASS: declining the confirmation prompt leaves hooks.json untouched")


def test_eof_does_not_authorize_changes(cli: str) -> None:
    with tempfile.TemporaryDirectory() as home:
        config_dir = Path(home) / "integration"
        config_dir.mkdir()
        env = os.environ.copy()
        for key in ("PROGRAMA_WORKSPACE_ID", "PROGRAMA_SURFACE_ID", "PROGRAMA_PANEL_ID", "PROGRAMA_TAB_ID"):
            env.pop(key, None)
        env.update(HOME=home, CFFIXED_USER_HOME=home, CODEX_HOME=str(config_dir))

        def invoke(action: str, consent: bool = False) -> subprocess.CompletedProcess:
            return subprocess.run(
                [cli, "codex", action] + (["--yes"] if consent else []),
                input="", capture_output=True, text=True, check=False, env=env,
            )

        def artifacts() -> dict:
            # The coordinator creates this lock before asking for consent; it is
            # not an installed hook or configuration artifact.
            coordination_lock = config_dir / ".programa-hooks.lock"
            return {str(path.relative_to(home)): path.read_bytes()
                    for path in Path(home).rglob("*")
                    if path.is_file() and path != coordination_lock}

        before = artifacts()
        declined = invoke("install-integration")
        _must(declined.returncode == 1, f"Non-interactive install without --yes must exit 1: {_merged(declined)}")
        _must("pass --yes" in _merged(declined), f"EOF must decline installation: {_merged(declined)}")
        _must(artifacts() == before, f"EOF must not authorize installation: {_merged(declined)}")
        installed = invoke("install-integration", consent=True)
        _must(installed.returncode == 0, f"explicit installation failed: {_merged(installed)}")
        before = artifacts()
        _must(bool(before), "explicit installation must produce managed artifacts")
        declined = invoke("uninstall-integration")
        _must(declined.returncode == 1, f"Non-interactive uninstall without --yes must exit 1: {_merged(declined)}")
        _must("pass --yes" in _merged(declined), f"EOF must decline uninstall: {_merged(declined)}")
        _must(artifacts() == before, f"EOF must not authorize uninstall: {_merged(declined)}")
        print("  PASS: EOF preserves installation and uninstallation artifacts")


def main() -> int:
    cli = _find_cli_binary()
    print(f"Using CLI: {cli}")

    test_eof_does_not_authorize_changes(cli)
    if sys.argv[1:] == ["--eof-only"]:
        return 0

    test_fresh_install(cli)
    test_idempotent_reinstall(cli)
    test_reinstall_moves_foreign_tables_out_of_block(cli)
    test_preserves_user_hooks_and_replaces_stale_entry(cli)
    test_decline_confirmation_leaves_file_untouched(cli)

    print("\nPASS: All codex install-integration tests passed")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
