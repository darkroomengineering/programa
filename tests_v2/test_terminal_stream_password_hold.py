#!/usr/bin/env python3
"""Nothing of a terminal leaves the Mac while it asks for a password.

Through the real send loop (`debug.terminal_stream.open`):
  1. A stream resumes where it left off, so the refusal in 3 is the hold's doing.
  2. Echo goes off with output waiting in a stalled stream. The stream is cut off and what it queued
     is gone.
  3. A phone that asks again, with its old resume point, hears that a password prompt is up and gets
     no terminal bytes. Its typing is refused.
  4. Echo comes back. The phone gets a snapshot under a new epoch, and can type again.
  5. A program that reads single keys without echo, like an agent or an editor, is not held.
  6. Turning the permission off cuts the stream off.
"""

from __future__ import annotations

import os
import secrets
import sys
import tempfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from pane_resize_test_support import wait_for_surface_command_roundtrip  # noqa: E402
from programa_client import ProgramaClient  # noqa: E402
from terminal_stream_support import HOLD_PASSWORD, PhoneStream, shows, type_text  # noqa: E402
from v2_support import must, read_terminal_text_until  # noqa: E402

SOCKET_PATH = os.environ.get("PROGRAMA_SOCKET", "/tmp/programa-debug.sock")


def phone_types(client: ProgramaClient, target: dict, text: str) -> bool:
    return bool((client._call("debug.terminal_stream.input", {**target, "text": text}) or {}).get("delivered"))


def run_script(client: ProgramaClient, target: dict, directory: Path, name: str, body: str) -> None:
    """Runs `body` in `sh`, so neither the shell's own line modes nor its echo of the command are in the way."""
    path = directory / f"{name}.sh"
    path.write_text(body, encoding="utf-8")
    type_text(client, target, f"sh {path}\n")


def run(client: ProgramaClient, target: dict, directory: Path) -> None:
    surface_id = target["surface_id"]
    # Keeps the journal alive between streams, or every resume point would be refused.
    client._call("debug.terminal_stream.attach", target)

    first = PhoneStream(client, target)
    ready = f"READY_{secrets.token_hex(4)}"
    type_text(client, target, f"printf 'READY_%s\\n' {ready.split('_')[1]}\n")
    first.receive_until(shows(ready), ready)
    first.receive_for(0.5)
    first.close()
    again = PhoneStream(client, target, resume=first.resume_point)
    again.receive_until(lambda s: s.resumed_at is not None, "a resume")
    must(not again.screens and again.resumed_at == first.resume_point[1], f"resumed elsewhere: {again.resumed_at}")
    more = f"MORE_{secrets.token_hex(4)}"
    type_text(client, target, f"printf 'MORE_%s\\n' {more.split('_')[1]}\n")
    again.receive_until(lambda s: more.encode() in s.resumed_data, more)
    again.receive_for(0.5)
    resume = (first.resume_point[0], int(again.resumed_at or 0) + len(again.resumed_data))

    # Without a reader, the pipe fills up and holds this output when the prompt appears.
    secret = f"HIDDEN_{secrets.token_hex(4)}"
    run_script(
        client, target, directory, "prompt",
        f"yes QUEUED_line | head -n 20000\nstty -echo\nsleep 1\necho {secret}\nread x\nstty echo\necho RELEASED\n",
    )
    read_terminal_text_until(client, surface_id, secret, timeout_s=30.0)
    before = len(again.resumed_data)
    again.receive_until(lambda s: s.status != "streaming", "the cut-off", timeout_s=5.0)
    must(again.status == "disconnected" and again.ended is None, f"the hold did not cut the stream off: {again.status}")
    must(len(again.resumed_data) == before and not again.screens, "queued output left the Mac during the hold")
    again.close()

    held = PhoneStream(client, target, resume=resume)
    held.receive_until(lambda s: bool(s.holds), "the hold")
    held.receive_for(1.5)
    must(held.holds == [HOLD_PASSWORD], f"wrong hold: {held.holds}")
    must(held.content_frames == 0 and held.resumed_at is None and not held.screens, f"output during the hold: {held.kinds}")
    must(not held.snapshot_ms, "a snapshot was taken during the hold")
    must(held.status == "streaming", f"the held stream ended: {held.status}")
    must(not phone_types(client, target, "x"), "the phone could type at a password prompt")

    type_text(client, target, "\n")
    held.receive_until(shows("RELEASED"), "the release")
    must(held.resumed_at is None and held.screens[0].epoch != resume[0], "output from before the hold was resumed")
    must(phone_types(client, target, "\n"), "the phone can't type after the hold")

    raw = f"RAW_{secrets.token_hex(4)}"
    screens = len(held.screens)
    run_script(
        client, target, directory, "raw", f"stty -icanon -echo\nsleep 1\necho {raw}\nsleep 1\nstty icanon echo\n"
    )
    held.receive_until(shows(raw), raw)
    held.receive_for(0.5)
    must(held.status == "streaming" and len(held.holds) == 1, f"a raw-mode program was held: {held.holds} {held.status}")
    must(len(held.screens) == screens, "a raw-mode program cost a snapshot")

    client._call("debug.terminal_stream.allow", {"stream_id": held.id, "allowed": False})
    held.receive_until(lambda s: s.status != "streaming", "the end of the permission", timeout_s=5.0)
    must(held.status == "disconnected", f"turning the permission off did not cut the stream off: {held.status}")
    held.close()
    client._call("debug.terminal_stream.detach", target)


def main() -> int:
    workspace_id = ""
    with ProgramaClient(SOCKET_PATH) as client:
        try:
            workspace_id = client.new_workspace()
            client.select_workspace(workspace_id)
            surface_id = client.list_surfaces(workspace_id)[0][1]
            wait_for_surface_command_roundtrip(client, workspace_id, surface_id)
            with tempfile.TemporaryDirectory(prefix="programa-hold-") as directory:
                run(client, {"workspace_id": workspace_id, "surface_id": surface_id}, Path(directory))
        finally:
            if workspace_id:
                try:
                    client.close_workspace(workspace_id)
                except Exception as exc:
                    print(f"cleanup failed: {exc}")
    print("PASS: a password prompt cuts a terminal stream off and releases it with a snapshot")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
