#!/usr/bin/env python3
"""A phone's terminal stream shows what the Mac shows, joined to live output without a gap or a repeat.

Everything goes through the real send loop (`debug.terminal_stream.open`):
  1. Open and drop streams while numbered lines are printed. In each, the snapshot and the output
     after it hold every number once and in order.
  2. Feed one stream's bytes to a second terminal of the same size, and compare its text with the
     first one's.
  3. Stop reading during a flood. The stream answers with a new snapshot, not with a gap.
  4. Clear the screen and leave an alternate screen the phone opened on. Neither can be followed from
     the output alone, so both bring a new snapshot.
It also prints how long the snapshots kept the main actor (report only).
"""

from __future__ import annotations

import os
import re
import secrets
import statistics
import sys
import tempfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from pane_resize_test_support import wait_for_surface_command_roundtrip  # noqa: E402
from programa_client import ProgramaClient  # noqa: E402
from terminal_stream_support import PhoneStream, shows, type_text  # noqa: E402
from v2_support import must, read_terminal_text_until, wait_for  # noqa: E402

SOCKET_PATH = os.environ.get("PROGRAMA_SOCKET", "/tmp/programa-debug.sock")
LINES = 2500
JOINS = 4
TIMED_SNAPSHOTS = 10

PRINTER = r"""
import sys, time
out = sys.stdout
for n in range(1, int(sys.argv[1]) + 1):
    out.write(f"\x1b[1;3{n % 8}mN{n:05d}\x1b[0m \x1b[48;5;{n % 256}m\u2500\u2500 \u6f22 wide\x1b[K\x1b[0m tail {n * 7}\n")
    out.flush()
    if n % 4 == 0:
        time.sleep(0.008)
"""


def numbers(text: bytes) -> list[int]:
    return [int(value) for value in re.findall(rb"N(\d{5})", text)]


def text_tail(client: ProgramaClient, target: dict, lines: int) -> list[str]:
    text = str((client._call("surface.read_text", {**target, "scrollback": True}) or {}).get("text") or "")
    rows = [row.rstrip() for row in text.rstrip().splitlines()]
    return rows[-lines:]


def check_join(client: ProgramaClient, source: dict, replay: dict, directory: Path) -> None:
    printer = directory / "printer.py"
    printer.write_text(PRINTER, encoding="utf-8")
    done = f"JOINED_{secrets.token_hex(4)}"
    type_text(client, source, f"python3 {printer} {LINES}; printf 'JOINED_%s\\n' {done.split('_')[1]}\n")

    # Not one given line: it can scroll away between two looks.
    wait_for(lambda: len(numbers("\n".join(text_tail(client, source, 200)).encode())) >= 50, timeout_s=20.0)

    for index in range(JOINS):
        stream = PhoneStream(client, source)
        stream.receive_until(lambda s: bool(s.screens) and len(numbers(bytes(s.screens[-1].data))) > 40, "live output")
        last = index == JOINS - 1
        if last:
            stream.receive_until(shows(done), done, timeout_s=90.0)
            stream.receive_for(1.0)
        stream.close()
        must(len(stream.screens) == 1, f"join {index} needed {len(stream.screens)} snapshots")
        screen = stream.screens[0]
        seen = numbers(screen.text)
        must(seen == list(range(seen[0], seen[0] + len(seen))), f"join {index} skips or repeats a line: {seen[:3]}...{seen[-3:]}")
        before = len(numbers(bytes(screen.seed)))
        must(before > 0, f"join {index} started before anything was printed")
        print(f"join {index}: {before} lines in the snapshot, {len(seen) - before} after it, epoch offset {screen.offset}")
        if last:
            must(seen[-1] == LINES, f"the last line never arrived: {seen[-1]}")

    # The second terminal parses what the phone would. RIS gives it stock settings and an empty screen first.
    fed = directory / "fed.bin"
    fed.write_bytes(b"\x1bc" + screen.fed)
    script = directory / "replay.sh"
    script.write_text(f"stty raw -echo\ncat {fed}\nsleep 600\n", encoding="utf-8")
    probe = PhoneStream(client, replay)
    probe.receive_until(lambda s: bool(s.screens), "the replay terminal's grid")
    probe.close()
    grid = (probe.screens[0].columns, probe.screens[0].rows)
    must(grid == (screen.columns, screen.rows), f"the terminals differ in size: {grid} and {(screen.columns, screen.rows)}")
    type_text(client, replay, f"sh {script}\n")
    read_terminal_text_until(client, replay["surface_id"], done, timeout_s=20.0)

    def same() -> bool:
        return text_tail(client, source, 900) == text_tail(client, replay, 900)

    try:
        wait_for(same, timeout_s=10.0)
    except Exception:
        expected, actual = text_tail(client, source, 900), text_tail(client, replay, 900)
        rows = [(i, a, b) for i, (a, b) in enumerate(zip(expected, actual)) if a != b]
        must(False, f"the replayed screen differs: rows {len(expected)} and {len(actual)}, first differences {rows[:3]}")


def check_overrun(client: ProgramaClient, source: dict) -> None:
    stream = PhoneStream(client, source)
    stream.receive_until(lambda s: bool(s.screens) and len(s.screens[-1].seed) == s.screens[-1].seed_bytes, "a snapshot")
    done = f"FLOODED_{secrets.token_hex(4)}"
    type_text(
        client, source, f"yes N00000_{secrets.token_hex(12)} | head -n 150000; printf 'FLOODED_%s\\n' {done.split('_')[1]}\n"
    )
    read_terminal_text_until(client, source["surface_id"], done, timeout_s=90.0)
    # PhoneStream fails on a gap, so reaching the end proves the snapshot replaced the lost output.
    stream.receive_until(shows(done), done, timeout_s=30.0)
    stream.close()
    must(len(stream.screens) >= 2, "a reader more than the journal behind got no new snapshot")
    print(f"overrun: {len(stream.screens) - 1} new snapshot(s)")


def check_silent_changes(client: ProgramaClient, source: dict) -> None:
    stream = PhoneStream(client, source)
    # `cat` waits without a prompt, where clearing the screen makes the shell print nothing.
    above = f"ABOVE_{secrets.token_hex(4)}"
    type_text(client, source, f"printf 'ABOVE_%s\\n1\\n2\\n3\\n' {above.split('_')[1]}; cat\n")
    stream.receive_until(shows(above), above)
    stream.receive_for(1.0)
    count = len(stream.screens)
    client._call("surface.clear_history", source)
    stream.receive_until(
        lambda s: len(s.screens) > count and len(s.screens[-1].seed) == s.screens[-1].seed_bytes, "a snapshot after clearing"
    )
    must(above.encode() not in stream.screens[-1].text, "the cleared screen still shows what was cleared")
    stream.close()
    client._call("surface.send_key", {**source, "key": "ctrl+c"})
    wait_for_surface_command_roundtrip(client, source["workspace_id"], source["surface_id"])

    primary, alternate = f"PRIMARY_{secrets.token_hex(4)}", f"ALTERNATE_{secrets.token_hex(4)}"
    type_text(
        client,
        source,
        f"printf 'PRIMARY_%s\\n' {primary.split('_')[1]}; printf '\\033[?1049hALTERNATE_%s' {alternate.split('_')[1]}; "
        "read x; printf '\\033[?1049l'\n",
    )
    read_terminal_text_until(client, source["surface_id"], alternate)
    stream = PhoneStream(client, source)
    stream.receive_until(shows(alternate), alternate)
    must(len(stream.screens) == 1 and primary.encode() not in stream.screens[0].text, "the snapshot shows the wrong screen")
    type_text(client, source, "\n")
    stream.receive_until(lambda s: len(s.screens) == 2 and shows(primary)(s), "the primary screen")
    stream.close()
    print("silent changes: clearing and leaving the alternate screen each brought a snapshot")


def report_timings(client: ProgramaClient, source: dict, directory: Path) -> None:
    done = f"FILLED_{secrets.token_hex(4)}"
    type_text(client, source, f"python3 {directory / 'printer.py'} 1400; printf 'FILLED_%s\\n' {done.split('_')[1]}\n")
    read_terminal_text_until(client, source["surface_id"], done, timeout_s=30.0)
    milliseconds: list[float] = []
    sizes: list[int] = []
    for _ in range(TIMED_SNAPSHOTS):
        stream = PhoneStream(client, source)
        stream.receive_until(lambda s: bool(s.screens) and len(s.screens[-1].seed) == s.screens[-1].seed_bytes, "a snapshot")
        stream.close()
        milliseconds += stream.snapshot_ms
        sizes += stream.snapshot_bytes
    screen = stream.screens[0]
    print(
        f"snapshot time on the main actor, {screen.columns}x{screen.rows} plus up to 1000 rows of scrollback, "
        f"{len(milliseconds)} snapshots: median {statistics.median(milliseconds):.2f} ms, max {max(milliseconds):.2f} ms; "
        f"size median {int(statistics.median(sizes))} bytes, max {max(sizes)} bytes"
    )


def main() -> int:
    workspaces: list[str] = []
    with ProgramaClient(SOCKET_PATH) as client:
        try:
            targets = []
            for _ in range(2):
                workspace_id = client.new_workspace()
                workspaces.append(workspace_id)
                client.select_workspace(workspace_id)
                surface_id = client.list_surfaces(workspace_id)[0][1]
                wait_for_surface_command_roundtrip(client, workspace_id, surface_id)
                targets.append({"workspace_id": workspace_id, "surface_id": surface_id})
            source, replay = targets
            with tempfile.TemporaryDirectory(prefix="programa-stream-") as directory:
                check_join(client, source, replay, Path(directory))
                check_overrun(client, source)
                check_silent_changes(client, source)
                report_timings(client, source, Path(directory))
        finally:
            for workspace_id in workspaces:
                try:
                    client.close_workspace(workspace_id)
                except Exception as exc:
                    print(f"cleanup failed: {exc}")
    print("PASS: a terminal stream reproduces the Mac's screen and never skips or repeats output")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
