#!/usr/bin/env python3
"""Regression: a deep split chain must not pin the main thread.

Splits made at runtime stop at SplitPolicy.maxPanesPerWorkspace, but session
restore bypasses the cap, so a deep chain can only arrive from a restored
session. Bonsplit used to host every split child in its own NSHostingView, so
each split level nested one more hosting view. AppKit rebuilds the window's
default key view loop on every subview insertion, and SwiftUI answers each
nested host's `acceptsFirstResponder` with a walk of the subtree below it, so
the work grew with the depth: 16 stacked panes held the main thread for ~14 s.

The test archives one window holding a plain workspace and a workspace with a
16-deep vertical chain, selected, and restores it through `snapshot.restore`
(the same restore path as launch). It then checks that `pane.list` (a
main-actor request) answers right after the restore, switches to the plain
workspace and back to the chain. Each step, and `pane.list` right after it and
again once the views have mounted, must answer within 1 s; the restore itself
within 5 s.

Run it against a tagged build, never the user's default socket:
  PROGRAMA_SOCKET=/tmp/programa-debug-<tag>.sock python3 tests_v2/test_deep_split_chain_stays_responsive.py
"""

from __future__ import annotations

import json
import os
import re
import subprocess
import sys
import tempfile
import time
import uuid
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from typing import Any, Dict, Optional

sys.path.insert(0, str(Path(__file__).parent))
from programa_client import ProgramaClient, ProgramaClientError
from v2_support import must as _must


SOCKET_PATH = (
    os.environ.get("PROGRAMA_SOCKET_PATH")
    or os.environ.get("PROGRAMA_SOCKET")
    or "/tmp/programa-debug.sock"
)
HISTORY_DIR = Path(os.path.expanduser("~/Library/Application Support/programa/session-history"))

PANES = 16
RESPONSE_LIMIT_S = 1.0
RESTORE_LIMIT_S = 5.0
MOUNT_S = 1.0


def _panel() -> Dict[str, Any]:
    return {
        "id": str(uuid.uuid4()).upper(),
        "type": "terminal",
        "isPinned": False,
        "isManuallyUnread": False,
        "listeningPorts": [],
        "terminal": {},
    }


def _workspace(title: str, panels: list, layout: Dict[str, Any]) -> Dict[str, Any]:
    return {
        "processTitle": title,
        "customTitle": title,
        "isPinned": False,
        "currentDirectory": os.path.expanduser("~"),
        "focusedPanelId": panels[0]["id"],
        "layout": layout,
        "panels": panels,
        "statusEntries": [],
        "logEntries": [],
    }


def _pane(panel: Dict[str, Any]) -> Dict[str, Any]:
    return {"type": "pane", "pane": {"panelIds": [panel["id"]], "selectedPanelId": panel["id"]}}


def _snapshot(plain_title: str, chain_title: str) -> Dict[str, Any]:
    plain_panel = _panel()
    plain = _workspace(plain_title, [plain_panel], _pane(plain_panel))

    panels = [_panel() for _ in range(PANES)]

    node = _pane(panels[-1])
    for panel in reversed(panels[:-1]):
        node = {
            "type": "split",
            "split": {"orientation": "vertical", "dividerPosition": 0.5, "first": _pane(panel), "second": node},
        }

    chain = _workspace(chain_title, panels, node)
    return {
        "version": 1,
        "createdAt": time.time(),
        "cleanShutdown": True,
        "windows": [
            {
                "tabManager": {"selectedWorkspaceIndex": 1, "workspaces": [plain, chain]},
                "sidebar": {"isVisible": True, "selection": "tabs", "width": 200},
            }
        ],
    }


def _find_workspace(c: ProgramaClient, title: str) -> Optional[tuple[str, str]]:
    """Returns (window_id, workspace_id) of the workspace with this title, in any window."""
    for window in c.list_windows():
        window_id = str(window.get("id") or "")
        if not window_id:
            continue
        for _, workspace_id, workspace_title, _ in c.list_workspaces(window_id):
            if workspace_title == title:
                return window_id, workspace_id
    return None


def _timed(fn, *args):
    start = time.monotonic()
    value = fn(*args)
    return value, time.monotonic() - start


def _sample_switches(client: ProgramaClient, plain: str, chain: str) -> None:
    """Replay outside the timed checks. Log frame names only, never the process report."""
    from test_idle_cpu import resolve_app_pid

    pid = resolve_app_pid(SOCKET_PATH)
    with tempfile.TemporaryDirectory() as root, ThreadPoolExecutor(max_workers=1) as pool:
        report = Path(root) / "switches.txt"
        # This app stays alive. Let sample read symbols after recording so it
        # spends its collection window on the switches, not an idle run loop.
        sample = pool.submit(
            subprocess.run, ["/usr/bin/sample", str(pid), "6", "1", "-file", str(report)],
            capture_output=True, timeout=66, check=True,
        )
        deadline = time.monotonic() + 7
        cycles = 0
        while not sample.done() and time.monotonic() < deadline:
            for workspace_id in (plain, chain):
                client.select_workspace(workspace_id)
                client._call("pane.list", {"workspace_id": workspace_id}, timeout_s=60.0)
                time.sleep(0.1)
            cycles += 1
        print(f"Diagnostic switch cycles: {cycles}", flush=True)
        sample.result()
        # Count inclusive frames too. A single run-loop entry point can
        # account for several unrelated view updates.
        frames: Counter[str] = Counter()
        main = False
        symbol = re.compile(
            r"^[ +!:|]*(\d+) (.+?) \(in (Programa DEV(?:\.debug\.dylib)?|AppKit|SwiftUI|SwiftUICore|QuartzCore)\)"
        )
        for line in report.read_text(errors="replace").splitlines():
            if re.search(r"Thread_\d+", line):
                if main:
                    break
                main = bool(re.search(r"Main Thread|main-thread", line))
                continue
            if main and (match := symbol.match(line)):
                frames[f"{match[3]} {match[2][:140]}"] += int(match[1])
            if main and "mach_msg2_trap" in line and (wait := re.match(r"^[ +!:|]*(\d+) ", line)):
                frames["run loop wait"] += int(wait[1])
        print(f"Run loop wait samples: {frames['run loop wait']}", flush=True)
        for module in ("Programa DEV", "AppKit", "SwiftUI", "QuartzCore"):
            hot = [pair for pair in frames.most_common() if pair[0].startswith(module)]
            for name, count in hot[:25]:
                print(f"switch frame {count:6d} {name}", flush=True)


def main() -> int:
    suffix = uuid.uuid4().hex[:8]
    plain_title = f"deep-split-plain-{suffix}"
    chain_title = f"deep-split-chain-{suffix}"
    archive_id = f"20000101-000000-programa-test-{suffix}"
    archive = HISTORY_DIR / f"{archive_id}.json"
    restored_window = ""
    results = []

    def check(name: str, ok: bool, detail: str = "") -> None:
        results.append(ok)
        print(f"{'PASS' if ok else 'FAIL'} {name} {detail}".rstrip(), flush=True)

    try:
        with ProgramaClient(SOCKET_PATH) as c:
            _must(c.ping(), "socket ping failed")

            HISTORY_DIR.mkdir(parents=True, exist_ok=True)
            archive.write_text(json.dumps(_snapshot(plain_title, chain_title)), encoding="utf-8")

            restore_start = time.monotonic()
            restored, restore_s = _timed(lambda: c._call("snapshot.restore", {"id": archive_id}, timeout_s=120.0))
            _must(
                ((restored or {}).get("restored") or {}).get("panels") == PANES + 1,
                f"snapshot.restore did not restore the {PANES}-panel chain: {restored}",
            )

            deadline = time.monotonic() + 30.0
            plain = _find_workspace(c, plain_title)
            chain = _find_workspace(c, chain_title)
            while (plain is None or chain is None) and time.monotonic() < deadline:
                time.sleep(0.2)
                plain = _find_workspace(c, plain_title)
                chain = _find_workspace(c, chain_title)
            _must(plain is not None and chain is not None, "restored workspaces never appeared")
            appeared_s = time.monotonic() - restore_start
            check(
                f"the restored workspaces answer within {RESTORE_LIMIT_S}s",
                appeared_s < RESTORE_LIMIT_S,
                f"restore={restore_s:.3f}s listed after {appeared_s:.3f}s",
            )
            restored_window, plain_id = plain
            chain_id = chain[1]
            time.sleep(MOUNT_S)

            def pane_list(workspace_id: str) -> tuple[int, float]:
                listed, elapsed = _timed(lambda: c._call("pane.list", {"workspace_id": workspace_id}, timeout_s=60.0))
                return len((listed or {}).get("panes") or []), elapsed

            def responsive(name: str, workspace_id: str, expected_panes: int) -> None:
                """Selects a workspace, then times pane.list right away and again once its views have mounted."""
                try:
                    _, select_s = _timed(lambda: c.select_workspace(workspace_id))
                    panes, immediate_s = pane_list(workspace_id)
                    time.sleep(MOUNT_S)
                    settled_panes, settled_s = pane_list(workspace_id)
                except ProgramaClientError as error:
                    check(name, False, f"socket gave up: {error}")
                    return
                ok = (
                    max(select_s, immediate_s, settled_s) < RESPONSE_LIMIT_S
                    and panes == expected_panes
                    and settled_panes == expected_panes
                )
                check(
                    name,
                    ok,
                    f"select={select_s:.3f}s pane.list={immediate_s:.3f}s settled pane.list={settled_s:.3f}s panes={settled_panes}",
                )

            responsive("showing the deep workspace stays responsive", chain_id, PANES)
            responsive("switching away stays responsive", plain_id, 1)
            responsive("switching back to the deep workspace stays responsive", chain_id, PANES)
            if os.environ.get("GITHUB_ACTIONS") == "true" and (
                not all(results) or os.environ.get("GITHUB_EVENT_NAME") == "workflow_dispatch"
            ):
                try:
                    _sample_switches(c, plain_id, chain_id)
                except (OSError, subprocess.SubprocessError, ProgramaClientError) as error:
                    print(f"Switch sample unavailable: {type(error).__name__}", flush=True)
    finally:
        archive.unlink(missing_ok=True)
        if restored_window:
            try:
                with ProgramaClient(SOCKET_PATH) as cleanup:
                    cleanup.close_window(restored_window)
            except ProgramaClientError:
                pass

    passed = sum(results)
    print(f"RESULT {passed}/{len(results)}", flush=True)
    return 0 if results and passed == len(results) else 1


if __name__ == "__main__":
    sys.exit(main())
