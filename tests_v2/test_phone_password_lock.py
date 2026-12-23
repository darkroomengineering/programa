#!/usr/bin/env python3
"""A password prompt locks a terminal to the Mac, with no raw stream attached to it.

  1. At a shell prompt the phone sees the terminal and can type into it.
  2. While a program reads a line without echo, the phone's live view says the terminal is locked,
     the preview is empty, and what the phone types never reaches the program.
  3. Once the prompt is answered on the Mac, the phone sees the terminal and can type again.
  4. A program that reads single keys without echo, like an agent or an editor, is not locked.
"""

from __future__ import annotations

import os
import secrets
import sys
import tempfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from pane_resize_test_support import wait_for_surface_command_roundtrip  # noqa: E402
from programa_client import ProgramaClient, ProgramaClientError  # noqa: E402
from terminal_stream_support import type_text  # noqa: E402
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


def run(client: ProgramaClient, target: dict, directory: Path) -> None:
    surface_id = target["surface_id"]
    ready = f"READY_{secrets.token_hex(4)}"
    must(phone_types(client, target, f"printf 'READY_%s\\n' {ready.split('_')[1]}\r"), "the phone can't type at a shell")
    read_terminal_text_until(client, surface_id, ready)
    must_be_open(client, target, ready)

    asking = f"ASKING_{secrets.token_hex(4)}"
    run_script(
        client, target, directory, "password",
        f"stty -echo\necho {asking}\nIFS= read -r answer\nstty echo\necho \"ANSWER<$answer>\"\n",
    )
    read_terminal_text_until(client, surface_id, asking)
    must_not_be_streamed(client, target)
    seen = view(client, target)
    must(seen["live"] == "authPrompt" and seen["locked"], f"the live view is open at a password prompt: {seen['live']}")
    must(seen["live_text"] is None and seen["preview_text"] is None, "the phone reads a terminal at a password prompt")
    must(not phone_types(client, target, "phone"), "the phone types at a password prompt")

    type_text(client, target, "mac\n")
    # The program got the Mac's line and nothing before it.
    read_terminal_text_until(client, surface_id, "ANSWER<mac>")
    wait_for(lambda: view(client, target)["live"] == "screen", timeout_s=5.0)
    must_be_open(client, target, "ANSWER<mac>")

    raw = f"RAW_{secrets.token_hex(4)}"
    run_script(
        client, target, directory, "raw",
        f"stty -icanon -echo min 1\necho {raw}\nkey=$(dd bs=1 count=1 2>/dev/null)\nstty icanon echo\necho \"KEY<$key>\"\n",
    )
    read_terminal_text_until(client, surface_id, raw)
    must_be_open(client, target, raw)
    must(phone_types(client, target, "k"), "the phone can't type into a program that reads keys")
    read_terminal_text_until(client, surface_id, "KEY<k>")


def main() -> int:
    workspace_id = ""
    with ProgramaClient(SOCKET_PATH) as client:
        try:
            workspace_id = client.new_workspace()
            client.select_workspace(workspace_id)
            surface_id = client.list_surfaces(workspace_id)[0][1]
            wait_for_surface_command_roundtrip(client, workspace_id, surface_id)
            with tempfile.TemporaryDirectory(prefix="programa-lock-") as directory:
                run(client, {"workspace_id": workspace_id, "surface_id": surface_id}, Path(directory))
        finally:
            if workspace_id:
                try:
                    client.close_workspace(workspace_id)
                except Exception as exc:
                    print(f"cleanup failed: {exc}")
    print("PASS: a password prompt locks a terminal to the Mac and unlocks it when it is answered")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
