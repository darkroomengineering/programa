#!/usr/bin/env python3
"""The raw-output journal is fed by the real PTY tee and is byte exact.

Through the DEBUG-only `debug.terminal_stream.*` methods:
  1. Attach, have the shell print a payload with escape sequences, UTF-8 and control bytes, and
     read it back from the journal byte for byte, with every read continuing at the offset the
     previous one returned.
  2. Print more than the 1 MiB journal holds and check the reader behind it gets an overrun with
     the exact window, then resumes from the oldest offset.
  3. Detach, print while detached, and check that re-attaching starts a new epoch past the output
     nobody journaled: offsets are Ghostty's count of the surface's output, attached or not.

The payload is typed as a `printf` command: typed escape characters would become key events, so
the shell itself must produce the bytes.
"""

from __future__ import annotations

import base64
import os
import secrets
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from programa_client import ProgramaClient, ProgramaClientError  # noqa: E402
from v2_support import must as _must, read_terminal_text_until as _read_terminal_text_until  # noqa: E402
from pane_resize_test_support import (  # noqa: E402
    wait_for_surface_command_roundtrip as _wait_for_surface_command_roundtrip,
)


SOCKET_PATH = os.environ.get("PROGRAMA_SOCKET", "/tmp/programa-debug.sock")
RING_BYTES = 1 << 20
READ_MAX = 64 * 1024


def _send_text(client: ProgramaClient, workspace_id: str, surface_id: str, text: str) -> None:
    # Raw send: ProgramaClient.send_surface would unescape the backslashes printf needs.
    client._call("surface.send_text", {"workspace_id": workspace_id, "surface_id": surface_id, "text": text})


def _read(client: ProgramaClient, surface_id: str, offset: int, max_bytes: int = READ_MAX) -> dict:
    return client._call(
        "debug.terminal_stream.read",
        {"surface_id": surface_id, "offset": offset, "max": max_bytes},
    ) or {}


def _read_until(client: ProgramaClient, surface_id: str, epoch: str, start: int, needle: bytes, timeout_s: float = 15.0) -> tuple[bytes, int]:
    """Reads from `start` until `needle` appears, checking that offsets never skip or repeat."""
    collected = bytearray()
    offset = start
    deadline = time.time() + timeout_s
    while time.time() < deadline:
        res = _read(client, surface_id, offset)
        _must(res.get("epoch") == epoch, f"epoch changed while attached: {res}")
        _must(res.get("overrun") is False, f"unexpected overrun reading from {offset}: {res}")
        data = base64.b64decode(str(res.get("base64") or ""))
        _must(int(res.get("next")) == offset + len(data), f"offsets are not continuous at {offset}: {res}")
        collected += data
        offset += len(data)
        if needle in collected:
            return bytes(collected), offset
        if not data:
            time.sleep(0.05)
    raise ProgramaClientError(f"journal never produced {needle!r}; read {len(collected)} bytes: {bytes(collected[-400:])!r}")


def _run(client: ProgramaClient, workspace_id: str, surface_id: str) -> None:
    caps = client.capabilities() or {}
    methods = set(caps.get("methods") or [])
    for method in ("debug.terminal_stream.attach", "debug.terminal_stream.read", "debug.terminal_stream.detach"):
        _must(method in methods, f"{method} missing from capabilities")

    target = {"workspace_id": workspace_id, "surface_id": surface_id}
    attached = client._call("debug.terminal_stream.attach", target) or {}
    epoch = str(attached.get("epoch") or "")
    start = int(attached.get("start"))
    _must(bool(epoch), f"attach returned no epoch: {attached}")
    _must(int(attached.get("end")) >= start, f"attach window is inverted: {attached}")
    again = client._call("debug.terminal_stream.attach", target) or {}
    _must(again.get("epoch") == epoch and int(again.get("start")) == start, f"a second attach changed the journal: {attached} -> {again}")

    # 1. Byte-exact payload. The echoed command line holds `\033` as four characters, so the
    # ESC-prefixed sequence below can only come from printf's output.
    marker = f"PROGRAMA_TAP_{secrets.token_hex(4)}"
    command = "printf '\\033[1;32m%s\\033[0m\\t\\342\\224\\200\\001|%s\\033[2K\\n' " + f"{marker} {marker}\n"
    expected = b"\x1b[1;32m" + marker.encode() + b"\x1b[0m\t\xe2\x94\x80\x01|" + marker.encode() + b"\x1b[2K"
    _send_text(client, workspace_id, surface_id, command)
    _, offset = _read_until(client, surface_id, epoch, start, expected)

    # 2. Overrun: a reader still at `offset` falls behind while the shell prints about 3 MB.
    behind = offset
    flood_done = f"PROGRAMA_FLOOD_DONE_{secrets.token_hex(4)}"
    _send_text(
        client,
        workspace_id,
        surface_id,
        f"yes PROGRAMA_FLOOD_LINE_{secrets.token_hex(4)} | head -n 100000; printf 'PROGRAMA_FLOOD_DONE_%s\\n' {flood_done.rsplit('_', 1)[1]}\n",
    )
    _read_terminal_text_until(client, surface_id, flood_done, timeout_s=90.0)
    _wait_for_surface_command_roundtrip(client, workspace_id, surface_id)

    lapped = _read(client, surface_id, behind)
    end = int(lapped.get("end"))
    oldest = int(lapped.get("oldest"))
    _must(lapped.get("overrun") is True, f"a reader more than 1 MiB behind was not told it overran: {lapped}")
    _must(end - behind > RING_BYTES, f"the flood did not pass the ring size: behind={behind} {lapped}")
    _must(behind < oldest and end - oldest <= RING_BYTES, f"overrun window is wrong: behind={behind} {lapped}")
    _must(not lapped.get("base64"), f"an overrun returned bytes: {lapped}")
    resumed = _read(client, surface_id, oldest)
    resumed_bytes = base64.b64decode(str(resumed.get("base64") or ""))
    _must(resumed.get("overrun") is False and len(resumed_bytes) == min(READ_MAX, end - oldest), f"resume from oldest failed: {resumed}")
    _must(b"PROGRAMA_FLOOD_LINE_" in resumed_bytes, f"resumed bytes are not the flood: {resumed_bytes[:200]!r}")

    # 3. Detach: output printed while detached is not journaled, but its bytes still count.
    detached = client._call("debug.terminal_stream.detach", target) or {}
    end_at_detach = int(detached.get("end"))
    quiet = f"PROGRAMA_DETACHED_{secrets.token_hex(4)}"
    _send_text(client, workspace_id, surface_id, f"printf 'PROGRAMA_DETACHED_%s\\n' {quiet.rsplit('_', 1)[1]}\n")
    _read_terminal_text_until(client, surface_id, quiet)
    try:
        _read(client, surface_id, end_at_detach)
        raise ProgramaClientError("read succeeded after detach")
    except ProgramaClientError as exc:
        _must("not_found" in str(exc), f"read after detach failed with the wrong error: {exc}")

    # The shell may still be printing its prompt. A chunk that races the attach is either before
    # `start` or in the journal, so the reads below hold whenever it lands.
    reattached = client._call("debug.terminal_stream.attach", target) or {}
    restart = int(reattached.get("start"))
    _must(restart >= end_at_detach + len(quiet), f"output printed while detached was not counted: detach={detached} reattach={reattached}")
    _must(reattached.get("epoch") != epoch, f"re-attach after a gap kept the old epoch: {reattached}")
    skipped = _read(client, surface_id, end_at_detach)
    _must(skipped.get("overrun") is True, f"a reader from before the gap was not told about it: {skipped}")
    after_gap = f"PROGRAMA_AFTER_GAP_{secrets.token_hex(4)}"
    _send_text(client, workspace_id, surface_id, f"printf 'PROGRAMA_AFTER_GAP_%s\\n' {after_gap.rsplit('_', 1)[1]}\n")
    _read_until(client, surface_id, str(reattached.get("epoch")), restart, after_gap.encode())
    client._call("debug.terminal_stream.detach", target)


def main() -> int:
    workspace_id = ""
    try:
        with ProgramaClient(SOCKET_PATH) as client:
            workspace_id = client.new_workspace()
            client.select_workspace(workspace_id)
            surfaces = client.list_surfaces(workspace_id)
            _must(bool(surfaces), f"workspace has no surface: {workspace_id}")
            surface_id = surfaces[0][1]
            _wait_for_surface_command_roundtrip(client, workspace_id, surface_id)
            _run(client, workspace_id, surface_id)
            client.close_workspace(workspace_id)
            workspace_id = ""
        print("PASS: terminal output journal is byte exact, reports overruns and stops on detach")
        return 0
    finally:
        if workspace_id:
            try:
                with ProgramaClient(SOCKET_PATH) as cleanup_client:
                    cleanup_client.close_workspace(workspace_id)
            except Exception:
                pass


if __name__ == "__main__":
    raise SystemExit(main())
