"""A phone for `debug.terminal_stream.open`, in Python: decodes the wire and refuses a gap or a repeat.

The methods run the app's real send loop, with the terminal, journal, gate and frames a phone gets.
"""

from __future__ import annotations

import base64
import re
import struct
import time
import uuid
from dataclasses import dataclass, field
from typing import Callable, Optional

from programa_client import ProgramaClient, ProgramaClientError
from v2_support import must

HELLO, RESUMED, SNAPSHOT, SEED, DATA, HOLD, HEARTBEAT, END = range(1, 9)
HOLD_PASSWORD = 2
HOLD_RESIZING = 3
CONTENT = (SEED, DATA)

_ESCAPES = re.compile(rb"\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)|\x1b\[[0-?]*[ -/]*[@-~]|\x1b[ -/]*[0-~]")


@dataclass
class Screen:
    """One snapshot and the output after it: what a phone's terminal engine is fed."""

    epoch: str
    offset: int
    columns: int
    rows: int
    seed_bytes: int
    seed: bytearray = field(default_factory=bytearray)
    data: bytearray = field(default_factory=bytearray)

    @property
    def fed(self) -> bytes:
        return bytes(self.seed + self.data)

    @property
    def text(self) -> bytes:
        return _ESCAPES.sub(b"", self.fed)


class PhoneStream:
    def __init__(self, client: ProgramaClient, target: dict, resume: Optional[tuple[str, int]] = None):
        self.client = client
        params = dict(target)
        if resume:
            params.update({"resume_epoch": resume[0], "resume_offset": resume[1]})
        self.id = str((client._call("debug.terminal_stream.open", params) or {})["stream_id"])
        self.buffer = bytearray()
        self.epoch = ""
        self.kinds: list[int] = []
        self.holds: list[int] = []
        self.ended: Optional[int] = None
        self.screens: list[Screen] = []
        self.resumed_at: Optional[int] = None
        self.resumed_data = bytearray()
        self.status = "streaming"
        self.snapshot_ms: list[float] = []
        self.snapshot_bytes: list[int] = []

    @property
    def content_frames(self) -> int:
        return sum(1 for kind in self.kinds if kind in CONTENT)

    @property
    def resume_point(self) -> tuple[str, int]:
        screen = self.screens[-1]
        return screen.epoch, screen.offset + len(screen.data)

    def receive(self) -> int:
        """Takes what is waiting and returns how many bytes that was."""
        res = self.client._call("debug.terminal_stream.receive", {"stream_id": self.id, "max": 1 << 20}) or {}
        data = base64.b64decode(str(res.get("base64") or ""))
        self.status = str(res["status"])
        self.snapshot_ms = [float(value) for value in res["snapshot_ms"]]
        self.snapshot_bytes = [int(value) for value in res["snapshot_bytes"]]
        self.buffer += data
        while len(self.buffer) >= 4:
            (length,) = struct.unpack_from(">I", self.buffer)
            must(0 < length <= 1 + 8 + 65536, f"frame length out of bounds: {length}")
            if len(self.buffer) < 4 + length:
                break
            body = bytes(self.buffer[4 : 4 + length])
            del self.buffer[: 4 + length]
            self._apply(body[0], body[1:])
        return len(data)

    def _apply(self, kind: int, payload: bytes) -> None:
        self.kinds.append(kind)
        if kind == HELLO:
            must(payload[0] == 1, f"unknown version {payload[0]}")
            self.epoch = str(uuid.UUID(bytes=payload[1:17]))
        elif kind == RESUMED:
            (self.resumed_at,) = struct.unpack(">Q", payload)
        elif kind == SNAPSHOT:
            offset, columns, rows, seed_bytes = struct.unpack(">QHHI", payload)
            self.screens.append(Screen(self.epoch, offset, columns, rows, seed_bytes))
        elif kind == SEED:
            screen = self.screens[-1]
            screen.seed += payload
            must(len(screen.seed) <= screen.seed_bytes and not screen.data, "the seed is longer than declared or late")
        elif kind == DATA:
            (offset,) = struct.unpack_from(">Q", payload)
            if self.screens:
                screen = self.screens[-1]
                must(len(screen.seed) == screen.seed_bytes, "data before the seed was complete")
                expected, sink = screen.offset + len(screen.data), screen.data
            else:
                must(self.resumed_at is not None, "data before a snapshot or a resume")
                expected, sink = int(self.resumed_at or 0) + len(self.resumed_data), self.resumed_data
            must(offset == expected, f"output has a gap or a repeat: expected offset {expected}, got {offset}")
            sink += payload[8:]
        elif kind == HOLD:
            self.holds.append(payload[0])
        elif kind == END:
            self.ended = payload[0]

    def receive_until(self, condition: Callable[["PhoneStream"], bool], what: str, timeout_s: float = 15.0) -> None:
        deadline = time.time() + timeout_s
        while True:
            count = self.receive()
            if condition(self):
                return
            if time.time() >= deadline:
                last = bytes(self.screens[-1].fed[-300:]) if self.screens else b""
                raise ProgramaClientError(
                    f"stream never showed {what}: status={self.status} kinds={self.kinds[-12:]} holds={self.holds} "
                    f"ended={self.ended} screens={len(self.screens)} last={last!r}"
                )
            if not count:
                time.sleep(0.03)

    def receive_for(self, seconds: float) -> None:
        deadline = time.time() + seconds
        while time.time() < deadline:
            if not self.receive():
                time.sleep(0.03)

    def close(self) -> None:
        self.client._call("debug.terminal_stream.close", {"stream_id": self.id})


def shows(text: str) -> Callable[[PhoneStream], bool]:
    needle = text.encode()
    return lambda stream: bool(stream.screens) and needle in stream.screens[-1].text


def type_text(client: ProgramaClient, target: dict, text: str) -> None:
    # Raw send: ProgramaClient.send_surface would unescape backslashes.
    client._call("surface.send_text", {**target, "text": text})
