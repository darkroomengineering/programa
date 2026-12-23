#!/usr/bin/env python3
"""
Measuring instrument (not a regression gate): does the terminal output journal ("the tap",
Sources/TerminalStreamHub.swift) or the phone stream that reads it slow typing?

One focused terminal in one app instance, measured on three sides:
  A: tap detached, which is what every user has.
  B: tap attached, with a separate process draining the journal at 30 Hz.
  C: a phone stream open, so the app's send loop reads the journal and checks the terminal on the
     main actor, with a separate process taking what it sends at 30 Hz.

Two workloads, because the cost scales with output bytes: a quiet prompt, and the same pane with a
background printer writing at a fixed rate. Each workload runs one discarded round, then 5
alternating rounds (A, B, C, A, B, C, ...) of 180 key events a side.

Every key is timed twice from the same start:
  command: until `debug.shortcut.simulate` replies, so the round trip through the main actor. The
           reply does not wait for the shell, and this is what the workspace churn check times.
  echo:    until a `surface.read_text` shows the typed character on screen. The tap runs on the
           thread that delivers the echo, so a stall there shows up here and not in `command`.

Keys cycle through the alphabet and the printer prints only digits, as plain scrolling lines. Both
only append, so a key has echoed once its letter is the last letter on screen, even when the tty
puts the echo in the middle of a printed line.

Report only: it exits non-zero when the measurement is broken (the tap could not attach, side B or C
drained no bytes, a key was not echoed), never because of a latency number.
"""

from __future__ import annotations

import base64
import multiprocessing
import os
import shlex
import statistics
import string
import sys
import tempfile
import time
from contextlib import contextmanager
from dataclasses import dataclass, field
from multiprocessing.connection import Connection
from pathlib import Path
from typing import Callable, Iterator, Optional

sys.path.insert(0, str(Path(__file__).resolve().parent))
from pane_resize_test_support import wait_for_surface_command_roundtrip  # noqa: E402
from programa_client import ProgramaClient, ProgramaClientError  # noqa: E402
from test_workspace_churn_up_arrow_lag import (  # noqa: E402
    compute_stats,
    focused_terminal_panel,
    keep_only_first_workspace,
)
from v2_support import RawSocketClient, must, resolve_target_socket, wait_for  # noqa: E402

ROUNDS = 5
KEY_EVENTS = 180
WARMUP_KEYS = 5
KEYS = string.ascii_lowercase
ECHO_TIMEOUT_S = 5.0
# After this long the echo may have scrolled off, so the scrollback is read too.
SCROLLED_OFF_S = 0.2
SETTLE_S = 0.3

READER_HZ = 30
READ_MAX_BYTES = 64 * 1024

PRINTER_FLAG = "--print-load"
PRINTER_HZ = 100
PRINTER_DIGITS = 78
PRINTER_LIFETIME_S = 900.0

PROBES = ("echo", "command")
STATISTICS = ("p95", "mean")
BROKEN = (ProgramaClientError, OSError, EOFError)


@dataclass
class DrainTotals:
    bytes: int
    reads: int
    overruns: int
    seconds: float


@dataclass
class Run:
    side: str
    # (probe, statistic) -> milliseconds
    ms: dict[tuple[str, str], float]
    text_read_ms: float
    drained: Optional[DrainTotals]


@dataclass
class Workload:
    name: str
    runs: list[Run] = field(default_factory=list)

    def values(self, side: str, probe: str, statistic: str) -> list[float]:
        return [run.ms[(probe, statistic)] for run in self.runs if run.side == side]


def verdict(a: list[float], b: list[float]) -> str:
    """Only a range that clears A's range entirely counts as a difference."""
    if min(b) > max(a):
        return "slower"
    if max(b) < min(a):
        return "faster"
    return "no measurable difference"


def spread(values: list[float]) -> str:
    return f"{statistics.median(values):.2f} ({min(values):.2f} to {max(values):.2f})"


@contextmanager
def always(cleanup: Callable[[], None]) -> Iterator[None]:
    """Runs `cleanup` on every exit without letting its failure hide the original one."""
    try:
        yield
    except BaseException:
        try:
            cleanup()
        except BROKEN as exc:
            print(f"cleanup also failed: {exc}")
        raise
    cleanup()


# The background printer, run inside the pane as `<this file> --print-load <dir>`.


def printer_line(index: int) -> bytes:
    return f"{index:0{PRINTER_DIGITS}d}\r\n".encode("ascii")


def print_load(control_dir: Path) -> int:
    alive = control_dir / "alive"
    alive.touch()
    try:
        started = time.monotonic()
        index = 0
        while (control_dir / "run").exists() and time.monotonic() - started < PRINTER_LIFETIME_S:
            os.write(sys.stdout.fileno(), printer_line(index))
            index += 1
            time.sleep(max(0.0, started + index / PRINTER_HZ - time.monotonic()))
    finally:
        alive.unlink(missing_ok=True)
    return 0


# The 30 Hz reader of sides B and C, in its own process so its work never competes with the key timer for the GIL.


def drain(socket_path: str, surface_id: str, offset: int, stream_id: str, conn: Connection) -> None:
    """Reads the journal from `offset`, or takes what the stream sends when `stream_id` is set."""
    drained = reads = overruns = 0
    try:
        with RawSocketClient(socket_path) as raw:
            started = time.monotonic()
            while True:
                reads += 1
                if stream_id:
                    res = raw.call("debug.terminal_stream.receive", {"stream_id": stream_id, "max": READ_MAX_BYTES})
                    must(res["status"] == "streaming", f"the stream ended: {res['status']}")
                    drained += len(base64.b64decode(res["base64"]))
                    # Every snapshot after the first replaces output the stream could not follow.
                    overruns = max(0, len(res["snapshot_ms"]) - 1)
                else:
                    res = raw.call(
                        "debug.terminal_stream.read",
                        {"surface_id": surface_id, "offset": offset, "max": READ_MAX_BYTES},
                    )
                    if res["overrun"]:
                        overruns += 1
                        offset = int(res["oldest"])
                    else:
                        drained += len(base64.b64decode(res["base64"]))
                        offset = int(res["next"])
                if reads == 1:
                    conn.send({"ready": True})
                if conn.poll(max(0.0, started + reads / READER_HZ - time.monotonic())):
                    break
            conn.send({"bytes": drained, "reads": reads, "overruns": overruns, "seconds": time.monotonic() - started})
    except BROKEN as exc:
        conn.send({"error": str(exc)})


def receive_from_reader(conn: Connection) -> dict:
    must(conn.poll(15.0), "the journal reader did not answer")
    message = conn.recv()
    must("error" not in message, f"the journal reader failed: {message.get('error')}")
    return message


class Harness:
    def __init__(self, raw: RawSocketClient, socket_path: str, workspace_id: str, surface_id: str):
        self.raw = raw
        self.socket_path = socket_path
        self.surface_id = surface_id
        self.target = {"workspace_id": workspace_id, "surface_id": surface_id}

    def last_letter(self, scrollback: bool) -> str:
        text = str(self.raw.call("surface.read_text", {**self.target, "scrollback": scrollback})["text"])
        return next((character for character in reversed(text) if character in KEYS), "")

    def send(self, text: str) -> None:
        # force: simulated keys count as a person's unsent draft.
        self.raw.call("surface.send_text", {**self.target, "text": text, "force": True})

    def detach(self) -> None:
        # Its own connection: after a timed-out call the shared one is out of step with its replies.
        with RawSocketClient(self.socket_path) as raw:
            raw.call("debug.terminal_stream.detach", self.target)

    def time_key(self, key: str) -> tuple[float, float, list[float]]:
        """Types one key; returns command ms, echo ms, and the duration of each screen read."""
        reads_ms: list[float] = []
        start = time.perf_counter()
        self.raw.call("debug.shortcut.simulate", {"combo": key})
        replied = time.perf_counter()
        while True:
            read_start = time.perf_counter()
            shown = self.last_letter(scrollback=read_start - start > SCROLLED_OFF_S)
            read_end = time.perf_counter()
            reads_ms.append((read_end - read_start) * 1000.0)
            if shown == key:
                return (replied - start) * 1000.0, (read_end - start) * 1000.0, reads_ms
            must(read_end - start < ECHO_TIMEOUT_S, f"key event missing: typed {key!r}, last letter shown is {shown!r}")

    def open_line(self) -> None:
        """Submits the typed line and starts another, which already shows the last of KEYS.

        One alphabet per line keeps it from wrapping: at the wrap a shell returns the cursor to
        column 0, where the printer overwrites the echo. A `:` command does nothing when submitted.
        """
        self.send("\n")
        time.sleep(SETTLE_S)
        self.send(f": {KEYS[-1]}")
        wait_for(lambda: self.last_letter(scrollback=True) == KEYS[-1], timeout_s=ECHO_TIMEOUT_S)
        time.sleep(SETTLE_S)

    def burst(self) -> tuple[dict[tuple[str, str], float], float]:
        samples: dict[str, list[float]] = {probe: [] for probe in PROBES}
        reads_ms: list[float] = []
        for index in range(WARMUP_KEYS + KEY_EVENTS):
            if index % len(KEYS) == 0:
                self.open_line()
            command_ms, echo_ms, key_reads_ms = self.time_key(KEYS[index % len(KEYS)])
            if index >= WARMUP_KEYS:
                samples["command"].append(command_ms)
                samples["echo"].append(echo_ms)
                reads_ms += key_reads_ms
        self.send("\n")

        ms: dict[tuple[str, str], float] = {}
        for probe in PROBES:
            stats = compute_stats(samples[probe])
            ms[(probe, "p95")] = stats.p95_ms
            ms[(probe, "mean")] = stats.avg_ms
        return ms, statistics.median(reads_ms)

    def run_detached(self) -> Run:
        self.detach()
        ms, text_read_ms = self.burst()
        return Run("A", ms, text_read_ms, None)

    def run_attached(self) -> Run:
        with always(self.detach):
            attached = self.raw.call("debug.terminal_stream.attach", self.target)
            return self.run_drained("B", int(attached["end"]), "")

    def run_streamed(self) -> Run:
        stream_id = str(self.raw.call("debug.terminal_stream.open", self.target)["stream_id"])

        def close() -> None:
            with RawSocketClient(self.socket_path) as raw:
                raw.call("debug.terminal_stream.close", {"stream_id": stream_id})

        with always(close):
            return self.run_drained("C", 0, stream_id)

    def run_drained(self, side: str, offset: int, stream_id: str) -> Run:
        context = multiprocessing.get_context("spawn")
        conn, child_conn = context.Pipe()
        reader = context.Process(
            target=drain,
            args=(self.socket_path, self.surface_id, offset, stream_id, child_conn),
            daemon=True,
        )
        reader.start()
        try:
            receive_from_reader(conn)
            ms, text_read_ms = self.burst()
            conn.send("stop")
            drained = DrainTotals(**receive_from_reader(conn))
        finally:
            reader.terminate()
            reader.join(timeout=5.0)
        must(drained.bytes > 0, f"side {side} drained no bytes: the tap did not see the pane's output")
        return Run(side, ms, text_read_ms, drained)

    def run_workload(self, name: str, check_load: Callable[[], None] = lambda: None) -> Workload:
        workload = Workload(name)
        for round_index in range(ROUNDS + 1):
            for run in (self.run_detached(), self.run_attached(), self.run_streamed()):
                check_load()
                if round_index > 0:
                    workload.runs.append(run)
        return workload

    def run_printer_workload(self, name: str) -> Workload:
        with tempfile.TemporaryDirectory(prefix="programa-tap-") as directory:
            run_file = Path(directory) / "run"
            alive_file = Path(directory) / "alive"

            def stop_printer() -> None:
                run_file.unlink(missing_ok=True)
                wait_for(lambda: not alive_file.exists(), timeout_s=10.0)

            run_file.touch()
            with always(stop_printer):
                command = [sys.executable, str(Path(__file__).resolve()), PRINTER_FLAG, directory]
                self.send(f"{shlex.join(command)} &\n")
                wait_for(alive_file.exists, timeout_s=15.0)
                return self.run_workload(
                    name,
                    lambda: must(alive_file.exists(), "the background printer stopped during the workload"),
                )


def report(workloads: list[Workload]) -> None:
    print("\n### Median and range (ms) of the per-run values\n")
    print("| Workload | Probe | Statistic | A: detached | B: attached, drained | C: phone stream | B against A | C against A |")
    print("| --- | --- | --- | --- | --- | --- | --- | --- |")
    for workload in workloads:
        for probe in PROBES:
            for statistic in STATISTICS:
                a = workload.values("A", probe, statistic)
                b = workload.values("B", probe, statistic)
                c = workload.values("C", probe, statistic)
                print(
                    f"| {workload.name} | {probe} | {statistic} | {spread(a)} | {spread(b)} | {spread(c)} "
                    f"| {verdict(a, b)} | {verdict(a, c)} |"
                )

    print("\n### Every run (ms)\n")
    print(
        "| Workload | Round | Side | Echo p95 | Echo mean | Command p95 | Command mean "
        "| Median text read | Bytes drained | Reads per second | Overruns |"
    )
    print("| --- | ---: | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |")
    for workload in workloads:
        for index, run in enumerate(workload.runs):
            values = " | ".join(f"{run.ms[(probe, statistic)]:.2f}" for probe in PROBES for statistic in STATISTICS)
            drained = "- | - | -"
            if run.drained:
                rate = run.drained.reads / run.drained.seconds
                drained = f"{run.drained.bytes} | {rate:.1f} | {run.drained.overruns}"
            print(f"| {workload.name} | {index // 3 + 1} | {run.side} | {values} | {run.text_read_ms:.2f} | {drained} |")

    print("\n### Verdicts\n")
    for workload in workloads:
        for side in ("B", "C"):
            for probe in PROBES:
                by_statistic = [
                    f"{statistic} {verdict(workload.values('A', probe, statistic), workload.values(side, probe, statistic))}"
                    for statistic in STATISTICS
                ]
                print(f"- {workload.name}, {side} against A, {probe}: {', '.join(by_statistic)}")

    text_read_ms = statistics.median(run.text_read_ms for workload in workloads for run in workload.runs)
    print(
        "\nLimiter: `echo` times the socket command round trip through the main actor and the PTY echo, "
        "seen by reading the screen text back to back, so it cannot resolve less than one text read "
        f"(median {text_read_ms:.2f} ms). `command` stops when the key command replies and does not wait "
        "for the echo. Runner jitter bounds both. Neither measures paint."
    )


def main() -> int:
    if len(sys.argv) == 3 and sys.argv[1] == PRINTER_FLAG:
        return print_load(Path(sys.argv[2]))

    print("## Typing latency with the terminal output journal detached, attached and streamed (report only)\n")
    print(
        f"{ROUNDS} alternating rounds per workload after one discarded round, {KEY_EVENTS} key events per run. "
        f"Reader: {READER_HZ} Hz. Printer: {len(printer_line(0)) * PRINTER_HZ} bytes per second at {PRINTER_HZ} Hz."
    )
    try:
        socket_path = resolve_target_socket(allow_main_socket=False)
        with ProgramaClient(socket_path) as client, RawSocketClient(socket_path) as raw:
            workspace_id = keep_only_first_workspace(client)
            surface_id = focused_terminal_panel(client)
            wait_for(lambda: client.is_terminal_focused(surface_id), timeout_s=10.0)
            harness = Harness(raw, socket_path, workspace_id, surface_id)
            wait_for_surface_command_roundtrip(client, workspace_id, surface_id)
            workloads = [harness.run_workload("quiet prompt"), harness.run_printer_workload("background printer")]
    except BROKEN as exc:
        print(f"\nFAIL: the measurement is broken: {exc}")
        return 1

    report(workloads)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
