#!/usr/bin/env python3
"""A password prompt locks a terminal to the Mac, with no raw stream attached to it.

  1. At a shell prompt the phone sees the terminal and can type into it.
  2. While a program reads a line without echo, the phone's live view says the terminal is locked,
     the preview is empty, and neither the phone nor Ultra can read or type there.
  3. Once the prompt is answered on the Mac, the phone sees the terminal and can type again.
  4. A program that reads single keys without echo, like an agent or an editor, is not locked.
"""

from __future__ import annotations

import os
import secrets
import sys
import tempfile
from collections.abc import Callable
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from pane_resize_test_support import wait_for_surface_command_roundtrip  # noqa: E402
from programa_client import ProgramaClient, ProgramaClientError  # noqa: E402
from terminal_stream_support import type_text  # noqa: E402
from test_mcp_server_e2e import McpError, ProgramaMcpClient, _find_mcp_binary  # noqa: E402
from v2_support import must, read_terminal_text_until, wait_for  # noqa: E402

SOCKET_PATH = os.environ.get("PROGRAMA_SOCKET", "/tmp/programa-debug.sock")


def view(client: ProgramaClient, target: dict) -> dict:
    return client._call("debug.terminal_stream.view", target) or {}


def phone_types(client: ProgramaClient, target: dict, text: str) -> bool:
    return bool((client._call("debug.terminal_stream.input", {**target, "text": text}) or {}).get("delivered"))


def must_be_open(client: ProgramaClient, target: dict, marker: str) -> None:
    seen = view(client, target)
    must(seen["live"] == "screen" and not seen["locked"], f"the phone is locked out at {marker}: {seen['live']}")
    must(marker in (seen["live_text"] or "") and marker in (seen["preview_text"] or ""), f"the phone misses {marker}")


def must_not_be_streamed(client: ProgramaClient, target: dict) -> None:
    try:
        client._call("debug.terminal_stream.read", {"surface_id": target["surface_id"], "offset": 0})
    except ProgramaClientError as exc:
        must("not_found" in str(exc), f"unexpected answer about the stream: {exc}")
        return
    must(False, "a raw stream is attached, so this would test its hold instead")


def run_script(client: ProgramaClient, target: dict, directory: Path, name: str, body: str) -> None:
    path = directory / f"{name}.sh"
    path.write_text(body, encoding="utf-8")
    type_text(client, target, f"sh {path}\n")


def must_be_locked(call: Callable[[], object]) -> None:
    try:
        call()
    except McpError as exc:
        must("terminal_locked" in str(exc) and "on the Mac" in str(exc), f"unexpected Ultra refusal: {exc}")
        return
    must(False, "Ultra reached a terminal at a password prompt")


def run(client: ProgramaClient, target: dict, directory: Path, ultra: ProgramaMcpClient, local: ProgramaMcpClient) -> None:
    surface_id = target["surface_id"]
    ready = f"READY_{secrets.token_hex(4)}"
    must(phone_types(client, target, f"printf 'READY_%s\\n' {ready.split('_')[1]}\r"), "the phone can't type at a shell")
    read_terminal_text_until(client, surface_id, ready)
    must_be_open(client, target, ready)
    uri = f"programa://surface/{surface_id}/text"
    must(ready in ultra.call_tool_structured("surface_read_text", target)["text"], "Ultra missed the ready shell")
    must(ready in ultra.read_resource(uri)[0]["text"], "Ultra missed the ready shell resource")

    asking = f"ASKING_{secrets.token_hex(4)}"
    run_script(
        client, target, directory, "password",
        f"sleep 1\nstty -echo\necho {asking}\nIFS= read -r answer\nstty echo\necho \"ANSWER<$answer>\"\n",
    )
    # Start a wait while the shell still echoes. Its next read must honor the new line mode.
    wait = {**target, "pattern": asking, "timeout_ms": 5000}
    must_be_locked(lambda: ultra.call_tool("surface_wait", wait))
    read_terminal_text_until(client, surface_id, asking)
    must_not_be_streamed(client, target)
    seen = view(client, target)
    must(seen["live"] == "authPrompt" and seen["locked"], f"the live view is open at a password prompt: {seen['live']}")
    must(seen["live_text"] is None and seen["preview_text"] is None, "the phone reads a terminal at a password prompt")
    must(not phone_types(client, target, "phone"), "the phone types at a password prompt")
    must_be_locked(lambda: ultra.call_tool("surface_wait", wait))
    must_be_locked(lambda: ultra.call_tool("surface_read_text", {**target, "scrollback": True}))
    must_be_locked(lambda: ultra.call_tool("surface_read_text", {**target, "protect_password_prompt": False}))
    must_be_locked(lambda: ultra.read_resource(uri))
    override = {**target, "answer_prompt": True, "force": True}
    must_be_locked(lambda: ultra.call_tool("surface_send_text", {**override, "text": "ultra"}))
    must_be_locked(lambda: ultra.call_tool("surface_send_paste", {**override, "text": "paste"}))
    must_be_locked(lambda: ultra.call_tool("surface_send_key", {**override, "key": "enter"}))
    must(asking in local.call_tool_structured("surface_read_text", target)["text"], "the ordinary MCP client lost access")

    opened = client._call("review.open", {**target, "mode": "uncommitted", "focus": False}, timeout_s=15.0)
    must(opened["source_surface_id"] == surface_id, "review targets the wrong terminal")
    review = {**target, "surface_id": opened["surface_id"]}
    comment = f"REVIEW_{secrets.token_hex(4)}"
    added = client._call("review.comment.add", {
        **review, "file_path": "src_foo.txt", "start_line": 2, "text": comment,
    })
    must_be_locked(lambda: ultra.call_tool("review_send_comments", review))
    pending = client._call("review.comment.list", review)["comments"]
    must(len(pending) == 1 and pending[0]["id"] == added["comment_id"] and pending[0]["text"] == comment,
         "Ultra lost the pending review comment while the terminal was locked")
    client._call("review.comment.remove", {**review, "comment_id": added["comment_id"]})

    type_text(client, target, "mac\n")
    # The program got the Mac's line and nothing before it.
    read_terminal_text_until(client, surface_id, "ANSWER<mac>")
    wait_for(lambda: view(client, target)["live"] == "screen", timeout_s=5.0)
    must_be_open(client, target, "ANSWER<mac>")
    must("ANSWER<mac>" in ultra.read_resource(uri)[0]["text"], "Ultra stayed locked after the answer")

    raw = f"RAW_{secrets.token_hex(4)}"
    run_script(
        client, target, directory, "raw",
        f"stty -icanon -echo min 1\necho {raw}\nkey=$(dd bs=1 count=1 2>/dev/null)\necho \"KEY<$key>\"\n"
        "key=$(dd bs=1 count=1 2>/dev/null)\nstty icanon echo\necho \"SECOND<$key>\"\n",
    )
    read_terminal_text_until(client, surface_id, raw)
    must_be_open(client, target, raw)
    must(phone_types(client, target, "k"), "the phone can't type into a program that reads keys")
    read_terminal_text_until(client, surface_id, "KEY<k>")
    must(raw in ultra.call_tool_structured("surface_read_text", target)["text"], "Ultra missed the raw terminal")
    ultra.call_tool("surface_send_text", {**target, "text": "u"})
    read_terminal_text_until(client, surface_id, "SECOND<u>")


def main() -> int:
    import shutil
    from test_review_diff_panel import _make_dirty_git_repo

    workspace_id = ""
    with ProgramaClient(SOCKET_PATH) as client:
        repo = _make_dirty_git_repo()
        try:
            workspace_id = client._call("workspace.create", {"cwd": str(repo)}, timeout_s=15.0)["workspace_id"]
            client.select_workspace(workspace_id)
            surface_id = client.list_surfaces(workspace_id)[0][1]
            wait_for_surface_command_roundtrip(client, workspace_id, surface_id)
            binary = _find_mcp_binary()
            env = {**os.environ, "PROGRAMA_SOCKET_PATH": SOCKET_PATH, "PROGRAMA_SOCKET": SOCKET_PATH}
            args = ["--tier", "collaborate"]
            with tempfile.TemporaryDirectory(prefix="programa-lock-") as directory, \
                    ProgramaMcpClient(binary, env, args=[*args, "--ultra"]) as ultra, \
                    ProgramaMcpClient(binary, env, args=args) as local:
                ultra.initialize()
                local.initialize()
                run(client, {"workspace_id": workspace_id, "surface_id": surface_id}, Path(directory), ultra, local)
        finally:
            if workspace_id:
                try:
                    client.close_workspace(workspace_id)
                except Exception as exc:
                    print(f"cleanup failed: {exc}")
            shutil.rmtree(repo)
    print("PASS: a password prompt locks a terminal to the Mac and unlocks it when it is answered")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
