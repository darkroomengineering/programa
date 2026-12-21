#!/usr/bin/env python3
"""Offline verification of first-party CLI help and examples against the CLI registry.

Runs strictly offline in a disposable home:
- tests both piped (non-TTY) and terminal (PTY) help output without sending terminal input;
- checks every registered first-party command and alias against the live descriptor table;
- parses every help example through the real CLI parser without invoking actions, sockets,
  waits, or filesystem writes;
- verifies send/send-key/prompt-agent/close-workspace examples name explicit synthetic targets
  and accurately distinguish typing from pressing Enter, submitting a prompt, and closing a workspace;
- proves negative fixtures fail for an obsolete flag, mismatched alias, implicit send target,
  and mislabeled submission.
"""

from __future__ import annotations

import json
import os
import re
import select
import shlex
import subprocess
import sys
import tempfile
import termios
import time
from pathlib import Path
from typing import Any, Callable


CLI_PATH = os.environ.get("PROGRAMA_CLI_BIN", "")

EXPLICIT_TARGET_FLAGS: dict[str, tuple[set[str], ...]] = {
    "send": ({"surface", "workspace"},),
    "send-key": ({"surface", "workspace"},),
    "send-panel": ({"panel"},),
    "send-key-panel": ({"panel"},),
    "prompt-agent": ({"surface", "workspace"},),
    "close-workspace": ({"workspace"},),
    "handoff": ({"from"}, {"to"}),
}

DISTINCTION_REQUIRED_COMMANDS = {
    "send",
    "send-key",
    "send-panel",
    "send-key-panel",
    "prompt-agent",
    "close-workspace",
}

DRAFT_GUARD_COMMANDS = {"send", "send-key", "send-panel", "send-key-panel", "prompt-agent"}

READ_OR_CHANGE_RE = re.compile(
    r"\b("
    r"read|reads|print|prints|list|lists|show|shows|dump|report|reports|check|checks|"
    r"find|search|inspect|subscribe|wait|block|capture|pipe|summarize|"
    r"type|types|send|sends|submit|submits|paste|pastes|press|presses|"
    r"open|opens|close|closes|create|creates|remove|removes|delete|deletes|"
    r"move|moves|reorder|rename|focus|select|switch|split|swap|join|break|resize|"
    r"set|clear|append|update|start|finish|claim|enqueue|dispatch|record|"
    r"install|uninstall|apply|save|restore|refresh|reload|restart|respawn|stop|run|"
    r"trigger|override|ask|manage|fan|attach|resume|publish|forward|signal|clean|launch|detect|call"
    r")\b",
    re.IGNORECASE,
)

CLAIMS_NO_SUBMIT_RE = re.compile(
    r"\b("
    r"does not press enter|doesn't press enter|without pressing enter|never presses? (enter|return)|"
    r"return is never pressed|does not (submit|execute|run)|doesn't (submit|execute|run)|"
    r"types? (text )?only|only types?"
    r")\b",
    re.IGNORECASE,
)

CLAIMS_SUBMIT_RE = re.compile(
    r"\b("
    r"press(es|ing)? enter|submits? (the |a )?(current |input )?(line|prompt|command)|"
    r"executes?( the)?( line| command)?|runs?( the)?( line| command)?|"
    r"\(\+ enter\)|and presses enter"
    r")\b",
    re.IGNORECASE,
)

BESPOKE_CONTRACT_FLAGS: dict[str, set[str]] = {
    "noArguments": set(),
    "focusPanel": {"panel", "workspace"},
    "readScreen": {"workspace", "surface", "lines", "scrollback"},
    "waitSurface": {"workspace", "surface", "pattern", "timeout", "lines", "agent-state", "exit"},
    "watchEvents": {"output", "format", "agent-state", "workspace-lifecycle", "needs-input", "envelope", "no-reconnect"},
    "setProgress": {"label", "workspace"},
    "listLog": {"limit", "workspace"},
}

HANDLER_PARSED_FLAGS: dict[str, set[str]] = {
    "shortcuts": set(),
    "feedback": {"email", "body", "image"},
    "themes": {"light", "dark", "opacity", "blur", "no-blur", "font", "font-size"},
    "config": {"file"},
    "run-job": set(),
}


def make_disposable_env(home: Path) -> dict[str, str]:
    xdg = home / "xdg"
    tmp = home / "tmp"
    xdg.mkdir(exist_ok=True)
    tmp.mkdir(exist_ok=True)
    env = dict(os.environ)
    for key in (
        "PROGRAMA_SOCKET",
        "PROGRAMA_SOCKET_PATH",
        "PROGRAMA_SOCKET_PASSWORD",
        "PROGRAMA_WORKSPACE_ID",
        "PROGRAMA_SURFACE_ID",
        "PROGRAMA_TAB_ID",
        "PROGRAMA_PANEL_ID",
        "PROGRAMA_CLAIM_TOKEN",
        "TMUX",
        "TMUX_PANE",
    ):
        env.pop(key, None)
    unused_socket = str(home / "unused-must-not-connect.sock")
    env.update(
        HOME=str(home),
        CFFIXED_USER_HOME=str(home),
        XDG_CONFIG_HOME=str(xdg),
        TMPDIR=str(tmp),
        PROGRAMA_SOCKET_PATH=unused_socket,
        PROGRAMA_SOCKET=unused_socket,
    )
    return env


def snapshot_tree(root: Path) -> list[tuple[str, int]]:
    entries: list[tuple[str, int]] = []
    for path in sorted(root.rglob("*")):
        rel = str(path.relative_to(root))
        size = path.stat().st_size if path.is_file() else -1
        entries.append((rel, size))
    return entries


def run_piped(args: list[str], env: dict[str, str]) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        [CLI_PATH, *args],
        stdin=subprocess.DEVNULL,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        check=False,
        timeout=5.0,
        env=env,
    )


def run_terminal(args: list[str], env: dict[str, str], timeout: float = 5.0) -> tuple[int, str]:
    """Run CLI attached to a PTY without writing any terminal input."""
    return run_on_terminal([CLI_PATH, *args], env, timeout)


def run_on_terminal(
    argv: list[str],
    env: dict[str, str],
    timeout: float = 5.0,
    spawn: Callable[..., subprocess.Popen[bytes]] = subprocess.Popen,
) -> tuple[int, str]:
    """Run argv attached to a PTY without writing any terminal input."""
    master, slave = os.openpty()
    proc: subprocess.Popen[bytes] | None = None
    chunks: list[bytes] = []

    def read_queued_output(deadline: float) -> None:
        while True:
            try:
                data = os.read(master, 8192)
            except BlockingIOError:
                return
            if not data:
                return
            chunks.append(data)
            if time.monotonic() > deadline:
                raise subprocess.TimeoutExpired(argv, timeout)

    try:
        # Output processing off, so the reader gets exactly the bytes the process wrote. With it
        # on, the terminal turns each "\n" into "\r\n", and when its output queue has one byte free
        # at a newline it stores the "\r", refuses the "\n", and adds a second "\r" on the retry.
        attrs = termios.tcgetattr(slave)
        attrs[1] &= ~termios.OPOST
        termios.tcsetattr(slave, termios.TCSANOW, attrs)
        # This copy of the terminal stays open until the process has exited and its output has
        # been read. When a process's exit closes the last copy, reads end with EIO, and macOS
        # drops output nobody has read yet if the terminal is in non-blocking mode.
        proc = spawn(
            argv,
            stdin=slave,
            stdout=slave,
            stderr=slave,
            close_fds=True,
            env=env,
        )
        os.set_blocking(master, False)
        deadline = time.monotonic() + timeout
        while proc.poll() is None:
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                proc.kill()
                proc.wait(timeout=2.0)
                raise subprocess.TimeoutExpired(argv, timeout)
            # The open copy of the terminal keeps the process's exit from waking this select, so
            # check for the exit often: a run ends at most this long after its process.
            ready, _, _ = select.select([master], [], [], min(0.01, remaining))
            if ready:
                read_queued_output(deadline)
        # Everything the process wrote is queued in the terminal now, and the open copy keeps it.
        read_queued_output(deadline)
        returncode = proc.returncode
    except BaseException:
        if proc is not None and proc.poll() is None:
            proc.kill()
            proc.wait(timeout=2.0)
        raise
    finally:
        # The master closes first, so closing the slave never waits for output to be read.
        os.close(master)
        os.close(slave)
    decoded = b"".join(chunks).decode("utf-8", errors="replace").replace("\r\n", "\n")
    return returncode, decoded


# Prints one line with its terminal in non-blocking mode, then exits. macOS drops terminal
# output nobody has read yet when the last non-blocking copy of the terminal closes.
LATE_READ_LINE = "terminal output printed before the process exits " * 8
LATE_READ_CHILD = f"""
import os, select
os.set_blocking(1, False)
data = {(LATE_READ_LINE + chr(10)).encode()!r}
while data:
    try:
        data = data[os.write(1, data):]
    except BlockingIOError:
        select.select([], [1], [], 1.0)
"""


def spawn_and_wait_for_exit(*args: Any, **kwargs: Any) -> subprocess.Popen[bytes]:
    """Start a process and return once it has exited: the reader runs late."""
    proc: subprocess.Popen[bytes] = subprocess.Popen(*args, **kwargs)
    try:
        proc.wait(timeout=5.0)
    except subprocess.TimeoutExpired:
        proc.kill()
        proc.wait(timeout=2.0)
        raise
    return proc


def check_terminal_reader_keeps_output_read_late(check: Callable[[bool, str], None], env: dict[str, str]) -> None:
    rc, text = run_on_terminal([sys.executable, "-I", "-c", LATE_READ_CHILD], env, spawn=spawn_and_wait_for_exit)
    expected = LATE_READ_LINE + "\n"
    check(
        rc == 0 and text == expected,
        f"terminal reader lost output printed before exit: rc={rc}, {len(text)} of {len(expected)} bytes read",
    )


# Pauses terminal output, measures how many bytes the terminal queues before a write is
# refused, then fills it again to one byte short and prints a newline. A terminal that turns
# "\n" into "\r\n" queues the "\r" in that last byte, refuses the "\n", and queues "\r\n" again
# when the write is retried. The last line reports the measured size. The measurement relies
# on macOS, which keeps queueing writes while output is paused; Linux refuses them instead.
FULL_BUFFER_CHILD = """
import os, termios
def write_all(data):
    while data:
        data = data[os.write(1, data):]
termios.tcflow(1, termios.TCOOFF)
os.set_blocking(1, False)
size = 0
while True:
    try:
        size += os.write(1, b"a")
    except BlockingIOError:
        break
os.set_blocking(1, True)
termios.tcflow(1, termios.TCOON)
termios.tcdrain(1)
termios.tcflow(1, termios.TCOOFF)
os.set_blocking(1, False)
write_all(b"b" * (size - 1))
try:
    newline_written = os.write(1, b"\\n") == 1
except BlockingIOError:
    newline_written = False
os.set_blocking(1, True)
termios.tcflow(1, termios.TCOON)
write_all((b"" if newline_written else b"\\n") + str(size).encode() + b"\\n")
"""


def check_terminal_reader_keeps_output_when_terminal_queue_fills(
    check: Callable[[bool, str], None], env: dict[str, str]
) -> None:
    rc, text = run_on_terminal([sys.executable, "-I", "-c", FULL_BUFFER_CHILD], env)
    size_line = text.rstrip("\n").rpartition("\n")[2]
    size = int(size_line) if size_line.isdigit() else 0
    expected = "a" * size + "b" * (size - 1) + "\n" + f"{size}\n"
    check(
        rc == 0 and size > 0 and text == expected,
        f"terminal reader changed output when the terminal's queue filled: rc={rc}, "
        f"{len(text)} characters read, {len(expected)} written, {text.count(chr(13))} carriage returns",
    )


def first_difference(terminal: str, piped: str) -> str:
    """Say where terminal output first differs from piped output."""
    if terminal == piped:
        return "same text"
    terminal_lines = terminal.splitlines()
    piped_lines = piped.splitlines()
    for number, (terminal_line, piped_line) in enumerate(zip(terminal_lines, piped_lines), start=1):
        if terminal_line != piped_line:
            return f"line {number}: terminal {terminal_line[:120]!r}, piped {piped_line[:120]!r}"
    if len(terminal_lines) != len(piped_lines):
        return f"terminal has {len(terminal_lines)} lines, piped has {len(piped_lines)}"
    return f"terminal has {len(terminal)} characters, piped has {len(piped)}"


def load_descriptors(env: dict[str, str]) -> list[dict[str, Any]]:
    proc = run_piped(["__cli-audit", "descriptors"], env)
    if proc.returncode != 0:
        raise RuntimeError(f"__cli-audit descriptors failed: rc={proc.returncode} {proc.stdout} {proc.stderr}")
    payload = json.loads(proc.stdout)
    return list(payload["descriptors"])


def audit_parse(argv: list[str], env: dict[str, str]) -> dict[str, Any]:
    proc = run_piped(["__cli-audit", "parse", "--", *argv], env)
    try:
        payload = json.loads(proc.stdout)
    except json.JSONDecodeError as exc:
        raise RuntimeError(
            f"__cli-audit parse emitted non-JSON for {argv!r}: rc={proc.returncode} "
            f"stdout={proc.stdout!r} stderr={proc.stderr!r}"
        ) from exc
    payload["_returncode"] = proc.returncode
    return payload


def extract_example_lines(help_text: str) -> list[tuple[str, str, bool]]:
    """Extract (command_part, label, has_inline_comment) tuples from Example:/Examples: blocks.

    Descriptive labels sit on their own preceding line ending with `:` so examples remain
    safe to copy into interactive zsh (where INTERACTIVE_COMMENTS is off by default).
    """
    lines = help_text.splitlines()
    examples: list[tuple[str, str, bool]] = []
    in_examples = False
    pending_label = ""
    for line in lines:
        stripped = line.strip()
        if re.match(r"^Examples?:\s*$", stripped):
            in_examples = True
            pending_label = ""
            continue
        if in_examples:
            if not stripped:
                in_examples = False
                pending_label = ""
                continue
            if not line.startswith(" ") and not line.startswith("\t"):
                in_examples = False
                pending_label = ""
                continue
            if stripped.endswith(":") and not stripped.startswith("programa "):
                pending_label = stripped[:-1].strip()
                continue
            cmd_part, inline_comment = split_command_and_comment(stripped)
            if cmd_part:
                label = " ".join(part for part in (pending_label, inline_comment) if part)
                examples.append((cmd_part, label, bool(inline_comment)))
                pending_label = ""
    return examples


def extract_top_level_command_names(commands_section: str) -> set[str]:
    """Extract exact command names declared in the `Commands:` help section."""
    names: set[str] = set()
    for line in commands_section.splitlines():
        stripped = line.strip()
        if not stripped or stripped.startswith("#"):
            continue
        # Handle pipe-separated combo lines such as:
        #   next-window | previous-window | last-window
        #   race list | race compare [session_id] ...
        for segment in stripped.split("|"):
            seg = segment.strip()
            if not seg:
                continue
            match = re.match(r"^([a-z0-9][a-z0-9-]*)\b", seg)
            if match:
                names.add(match.group(1))
    return names


def split_command_and_comment(line: str) -> tuple[str, str]:
    in_single = False
    in_double = False
    escaped = False
    for idx, ch in enumerate(line):
        if escaped:
            escaped = False
            continue
        if ch == "\\" and not in_single:
            escaped = True
            continue
        if ch == "'" and not in_double:
            in_single = not in_single
            continue
        if ch == '"' and not in_single:
            in_double = not in_double
            continue
        if ch == "#" and not in_single and not in_double and (idx == 0 or line[idx - 1].isspace()):
            return line[:idx].strip(), line[idx + 1 :].strip()
    return line.strip(), ""


def extract_programa_argv(command_line: str) -> list[str]:
    """Extract the `programa ...` argv from a shell example (handling pipes and `< file`)."""
    tokens = shlex.split(command_line)
    # Take the segment after the last pipe if the example pipes stdin into `programa`.
    if "|" in tokens:
        pipe_idx = len(tokens) - 1 - tokens[::-1].index("|")
        tokens = tokens[pipe_idx + 1 :]
    # Strip trailing input redirection (`< mission.json`).
    cleaned: list[str] = []
    idx = 0
    while idx < len(tokens):
        tok = tokens[idx]
        if tok == "<":
            idx += 2
            continue
        if tok.startswith("<") and len(tok) > 1:
            idx += 1
            continue
        cleaned.append(tok)
        idx += 1
    if not cleaned or cleaned[0] != "programa":
        raise ValueError(f"example does not invoke 'programa': {command_line!r}")
    return cleaned[1:]


def extract_documented_flags(help_text: str) -> set[str]:
    """Extract long `--flag` names declared in Flags:/Options: sections."""
    lines = help_text.splitlines()
    documented: set[str] = set()
    in_flags = False
    for line in lines:
        stripped = line.strip()
        if re.match(r"^(Flags|Options)\b.*:\s*$", stripped):
            in_flags = True
            continue
        if in_flags:
            if not stripped:
                in_flags = False
                continue
            if not line.startswith(" ") and not line.startswith("\t"):
                in_flags = False
                continue
            # Match leading flag definitions like `--foo`, `-S, --signal`, etc.
            match = re.match(r"^\s*(?:-[A-Za-z],\s*)?--([a-z0-9][a-z0-9-]*)\b", line)
            if match:
                documented.add(match.group(1))
    return documented


def supported_flags_for(descriptor: dict[str, Any]) -> set[str] | None:
    contract = descriptor["argument_contract"]
    if contract == "registered":
        grammar = descriptor.get("grammar") or {}
        return set(grammar.get("value_options", [])) | set(grammar.get("boolean_options", []))
    if contract in BESPOKE_CONTRACT_FLAGS:
        return BESPOKE_CONTRACT_FLAGS[contract]
    if contract == "handlerParsed" and descriptor["canonical"] in HANDLER_PARSED_FLAGS:
        return HANDLER_PARSED_FLAGS[descriptor["canonical"]]
    return None


def strip_negated_submit_phrases(label: str) -> str:
    return re.sub(
        r"\b(does not|doesn't|without|never)\s+(press(ing|es)?\s+(enter|return)|submit(s|ting)?|execute(s|d)?|run(s|ning)?)\b",
        "",
        label,
        flags=re.IGNORECASE,
    )


def audit_command_help(
    descriptor: dict[str, Any],
    help_text: str,
    parse_fn: Callable[[list[str]], dict[str, Any]],
) -> list[str]:
    """Validate one command's help text and examples against its descriptor and parser."""
    canonical = descriptor["canonical"]
    names = set(descriptor["names"])
    errors: list[str] = []

    if "Usage:" not in help_text:
        errors.append(f"{canonical}: help text is missing a 'Usage:' line")

    # Description must state what the command reads or changes.
    body_lines = [
        line.strip()
        for line in help_text.splitlines()
        if line.strip()
        and not line.strip().startswith(("programa ", "Usage:", "Flags:", "Options", "Example", "Subcommands:", "Actions:", "Commands:", "Named colors:", "Output:"))
    ]
    description = " ".join(body_lines)
    if not READ_OR_CHANGE_RE.search(description):
        errors.append(f"{canonical}: help description does not state what the command reads or changes")

    # Every documented flag in Flags:/Options: must be supported by the descriptor.
    supported = supported_flags_for(descriptor)
    if supported is not None:
        documented = extract_documented_flags(help_text)
        obsolete_docs = sorted(documented - supported)
        if obsolete_docs:
            errors.append(
                f"{canonical}: help documents unsupported/obsolete flag(s) {obsolete_docs} "
                f"(supported: {sorted(supported)})"
            )

    examples = extract_example_lines(help_text)
    if not examples:
        errors.append(f"{canonical}: help text has no Example:/Examples: commands")
        return errors

    saw_typing_only_send = False
    saw_enter_send = False

    for cmd_part, comment, has_inline_comment in examples:
        if has_inline_comment:
            errors.append(
                f"{canonical}: example {cmd_part!r} has an inline `#` comment "
                "(put descriptions on a separate line so examples copy safely into default zsh)"
            )
        try:
            argv = extract_programa_argv(cmd_part)
        except ValueError as exc:
            errors.append(f"{canonical}: {exc}")
            continue

        parsed = parse_fn(argv)
        if not parsed.get("ok"):
            errors.append(f"{canonical}: example {cmd_part!r} failed offline parser: {parsed.get('error')}")
            continue

        invoked = parsed.get("command")
        parsed_canonical = parsed.get("canonical")
        if parsed_canonical != canonical or invoked not in names:
            errors.append(
                f"{canonical}: example {cmd_part!r} targets {invoked!r} (canonical {parsed_canonical!r}), "
                f"expected one of {sorted(names)}"
            )
            continue

        options = parsed.get("options") or {}
        positionals = parsed.get("positionals") or []

        # Explicit synthetic target checks for terminal-input & workspace-close commands.
        if canonical in EXPLICIT_TARGET_FLAGS:
            for required_group in EXPLICIT_TARGET_FLAGS[canonical]:
                if not any(flag in options for flag in required_group):
                    errors.append(
                        f"{canonical}: example {cmd_part!r} uses an implicit target; "
                        f"must explicitly pass one of {sorted('--' + f for f in required_group)}"
                    )

        # Typing vs pressing Enter vs submitting a prompt checks.
        if canonical in {"send", "send-panel"}:
            payload = " ".join(positionals)
            presses_enter = ("\\n" in payload) or ("\\r" in payload) or ("\n" in payload) or ("\r" in payload)
            if presses_enter:
                saw_enter_send = True
                if comment and CLAIMS_NO_SUBMIT_RE.search(comment):
                    errors.append(
                        f"{canonical}: mislabeled submission in {cmd_part!r} "
                        f"(payload contains newline/CR yet comment says {comment!r})"
                    )
            else:
                saw_typing_only_send = True
                if comment and CLAIMS_SUBMIT_RE.search(strip_negated_submit_phrases(comment)):
                    errors.append(
                        f"{canonical}: mislabeled submission in {cmd_part!r} "
                        f"(payload has no \\n/\\r yet comment claims submission: {comment!r})"
                    )
        elif canonical in {"send-key", "send-key-panel"}:
            key = (positionals[0].lower() if positionals else "")
            if key in {"enter", "return"} and comment and CLAIMS_NO_SUBMIT_RE.search(comment):
                errors.append(
                    f"{canonical}: mislabeled submission in {cmd_part!r} "
                    f"(key {key!r} submits the line yet comment says {comment!r})"
                )
        elif canonical == "prompt-agent":
            if comment and CLAIMS_NO_SUBMIT_RE.search(comment):
                errors.append(
                    f"{canonical}: mislabeled submission in {cmd_part!r} "
                    f"(prompt-agent always submits + presses Enter yet comment says {comment!r})"
                )

    # Ensure send / send-panel show both typing-only and Enter-pressing examples.
    if canonical in {"send", "send-panel"}:
        if not saw_typing_only_send:
            errors.append(f"{canonical}: examples must include a typing-only example without \\n or \\r")
        if not saw_enter_send:
            errors.append(f"{canonical}: examples must include an Enter-pressing example with \\n or \\r")

    # Ensure send / send-key / send-panel / send-key-panel / prompt-agent / close-workspace
    # clearly distinguish typing, pressing Enter, submitting a prompt, and closing a workspace.
    if canonical in DISTINCTION_REQUIRED_COMMANDS:
        lower = help_text.lower()
        for concept, needles in [
            ("typing", ("type", "typing")),
            ("pressing Enter", ("enter",)),
            ("submitting a prompt", ("prompt-agent", "submit")),
            ("closing a workspace", ("close-workspace",)),
        ]:
            if not any(needle in lower for needle in needles):
                errors.append(f"{canonical}: help must distinguish {concept} (missing {needles})")

    # Preserve draft guard and prompt approval documentation.
    if canonical in DRAFT_GUARD_COMMANDS:
        for token in ("--force", "--answer-prompt", "draft_in_progress", "agent_awaiting_approval"):
            if token not in help_text:
                errors.append(f"{canonical}: help lost draft/approval protection documentation ({token})")

    return errors


def main() -> int:
    if not CLI_PATH or not Path(CLI_PATH).is_file() or not os.access(CLI_PATH, os.X_OK):
        print("FAIL: PROGRAMA_CLI_BIN must point to an executable programa CLI")
        return 1

    failures: list[str] = []

    def check(condition: bool, message: str) -> None:
        if not condition:
            failures.append(message)

    with tempfile.TemporaryDirectory(prefix="pcli-help-audit-", dir="/tmp") as raw_home:
        home = Path(raw_home)
        env = make_disposable_env(home)
        baseline_tree = snapshot_tree(home)

        # 0. The terminal reader returns exactly what a process printed, even when it reads late
        #    or the terminal's output queue fills.
        check_terminal_reader_keeps_output_read_late(check, env)
        check_terminal_reader_keeps_output_when_terminal_queue_fills(check, env)

        descriptors = load_descriptors(env)
        check(len(descriptors) >= 50, f"unexpectedly small descriptor list: {len(descriptors)}")

        # 1. Top-level piped and terminal help must succeed and agree, with no writes.
        top_piped_help = run_piped(["help"], env)
        top_piped_flag = run_piped(["--help"], env)
        top_piped_short = run_piped(["-h"], env)
        top_tty_rc, top_tty_help = run_terminal(["help"], env)
        top_tty_flag_rc, top_tty_flag = run_terminal(["--help"], env)

        check(top_piped_help.returncode == 0 and top_piped_help.stderr == "", f"piped `help` failed: {top_piped_help}")
        check(top_piped_flag.returncode == 0 and top_piped_flag.stdout == top_piped_help.stdout, "piped `--help` diverged from `help`")
        check(top_piped_short.returncode == 0 and top_piped_short.stdout == top_piped_help.stdout, "piped `-h` diverged from `help`")
        check(
            top_tty_rc == 0 and top_tty_help == top_piped_help.stdout,
            f"terminal `help` diverged from piped `help` (rc={top_tty_rc}; {first_difference(top_tty_help, top_piped_help.stdout)})",
        )
        check(
            top_tty_flag_rc == 0 and top_tty_flag == top_piped_help.stdout,
            f"terminal `--help` diverged from piped `help` (rc={top_tty_flag_rc}; {first_difference(top_tty_flag, top_piped_help.stdout)})",
        )
        check("Usage:" in top_piped_help.stdout and "Commands:" in top_piped_help.stdout, "top-level help missing sections")

        # 2. Hidden commands stay hidden; visible commands stay visible; passthrough stays passthrough.
        commands_section = top_piped_help.stdout.split("Commands:", 1)[-1].split("Environment:", 1)[0]
        listed_command_names = extract_top_level_command_names(commands_section)
        visible_commands = [d for d in descriptors if not d["hidden"]]
        hidden_commands = [d for d in descriptors if d["hidden"]]
        passthrough_commands = [d for d in descriptors if d["help_policy"] == "passthrough"]

        check({d["canonical"] for d in hidden_commands} >= {"debug-terminals", "codex-hook", "opencode-hook", "__tmux-compat"},
              f"expected hidden commands missing from registry: {[d['canonical'] for d in hidden_commands]}")
        check({d["canonical"] for d in passthrough_commands} == {"claude-teams", "__tmux-compat"},
              f"unexpected passthrough commands: {[d['canonical'] for d in passthrough_commands]}")

        for desc in hidden_commands:
            for name in desc["names"]:
                check(
                    name not in listed_command_names,
                    f"hidden command {name!r} leaked into top-level `programa help`",
                )
        for desc in visible_commands:
            for name in desc["names"]:
                check(
                    name in listed_command_names,
                    f"visible command {name!r} missing from top-level `programa help`",
                )

        # 3. Audit every first-party command & alias (piped + terminal help + offline example parsing).
        parse_fn = lambda argv: audit_parse(argv, env)
        by_name = {name: d for d in descriptors for name in d["names"]}

        for desc in descriptors:
            if desc["help_policy"] == "passthrough":
                continue
            for name in desc["names"]:
                piped = run_piped([name, "--help"], env)
                short = run_piped([name, "-h"], env)
                tty_rc, tty_out = run_terminal([name, "--help"], env)

                check(piped.returncode == 0 and piped.stderr == "", f"piped `{name} --help` failed: rc={piped.returncode} err={piped.stderr!r}")
                check(short.returncode == 0 and short.stdout == piped.stdout, f"piped `{name} -h` diverged from `--help`")
                check(
                    tty_rc == 0 and tty_out == piped.stdout,
                    f"terminal `{name} --help` diverged from piped help (rc={tty_rc}; {first_difference(tty_out, piped.stdout)})",
                )

                if piped.returncode == 0:
                    for err in audit_command_help(desc, piped.stdout, parse_fn):
                        failures.append(f"[{name}] {err}")

        # 4. Preserve passthrough arguments, literal `--`, draft guards, and prompt approvals offline.
        passthrough_checks = [
            (["claude-teams", "--help"], "claude-teams"),
            (["claude-teams", "--model", "sonnet", "--continue"], "claude-teams"),
            (["__tmux-compat", "list-panes", "-a"], "__tmux-compat"),
        ]
        for argv, expected_canonical in passthrough_checks:
            parsed = parse_fn(argv)
            check(
                parsed.get("ok") is True
                and parsed.get("passthrough") is True
                and parsed.get("canonical") == expected_canonical
                and parsed.get("positionals") == argv[1:],
                f"passthrough command {argv!r} was not preserved verbatim: {parsed!r}",
            )

        literal_force = parse_fn(["send", "--surface", "surface:2", "--", "--force"])
        check(
            literal_force.get("ok") is True
            and "force" not in (literal_force.get("options") or {})
            and literal_force.get("positionals") == ["--force"],
            f"literal `--` failed to protect `--force` in send: {literal_force!r}",
        )
        literal_approval = parse_fn(["send", "--surface", "surface:2", "--", "--answer-prompt"])
        check(
            literal_approval.get("ok") is True
            and "answer-prompt" not in (literal_approval.get("options") or {})
            and literal_approval.get("positionals") == ["--answer-prompt"],
            f"literal `--` failed to protect `--answer-prompt` in send: {literal_approval!r}",
        )
        literal_key = parse_fn(["send-key", "--surface", "surface:2", "--", "enter"])
        check(
            literal_key.get("ok") is True and literal_key.get("positionals") == ["enter"],
            f"literal `--` failed for send-key: {literal_key!r}",
        )
        literal_job = parse_fn(["run-job", "tests", "--", "swift", "test", "--filter", "Foo"])
        check(literal_job.get("ok") is True, f"literal `--` failed for run-job: {literal_job!r}")

        for guarded in [
            ["send", "--surface", "surface:2", "--force", "--answer-prompt", "ok"],
            ["send-key", "--surface", "surface:2", "--force", "--answer-prompt", "enter"],
            ["send-panel", "--panel", "surface:2", "--force", "--answer-prompt", "ok"],
            ["send-key-panel", "--panel", "surface:2", "--force", "--answer-prompt", "enter"],
            ["prompt-agent", "--surface", "surface:2", "--force", "--answer-prompt", "continue"],
            ["handoff", "--from", "surface:3", "--to", "surface:2", "--force"],
        ]:
            parsed = parse_fn(guarded)
            check(parsed.get("ok") is True, f"draft/approval flag rejected on {guarded!r}: {parsed!r}")

        handoff_approval = parse_fn(["handoff", "--from", "surface:3", "--to", "surface:2", "--answer-prompt"])
        check(
            handoff_approval.get("ok") is False,
            f"handoff unexpectedly accepted --answer-prompt: {handoff_approval!r}",
        )

        # 5. Negative fail fixtures: obsolete flag, mismatched alias, implicit send target, mislabeled submission.
        send_desc = by_name["send"]
        send_key_desc = by_name["send-key"]
        prompt_desc = by_name["prompt-agent"]
        rename_desc = by_name["rename-workspace"]
        select_ws_desc = by_name["select-workspace"]
        tree_desc = by_name["tree"]

        fail_fixtures: list[tuple[str, dict[str, Any], str, str]] = [
            (
                "obsolete flag in example",
                send_desc,
                """
                Usage: programa send [flags] [--] <text>

                Type text into a terminal surface. Distinguish typing from Enter, prompt-agent, and close-workspace.
                Guards: --force (draft_in_progress), --answer-prompt (agent_awaiting_approval).

                Examples:
                  Type text only (does not press Enter):
                    programa send --surface surface:2 --legacy-newline "echo hello"
                  Press Enter:
                    programa send --surface surface:2 "ls -la\\n"
                """,
                "unknown option --legacy-newline",
            ),
            (
                "obsolete bare-index target",
                select_ws_desc,
                """
                Usage: programa select-workspace --workspace <id|ref>

                Select the specified workspace.

                Example:
                  programa select-workspace --workspace 0
                """,
                "invalid handle '0'",
            ),
            (
                "obsolete documented flag in Flags section",
                tree_desc,
                """
                Usage: programa tree [flags]

                Print the hierarchy of windows, workspaces, panes, and surfaces.

                Flags:
                  --all        Include all windows
                  --json       Obsolete subcommand flag

                Example:
                  programa tree --all
                """,
                "unsupported/obsolete flag",
            ),
            (
                "mismatched alias (unknown alias)",
                rename_desc,
                """
                Usage: programa rename-workspace [--workspace <id|ref>] [--] <title>

                Rename a workspace.

                Example:
                  programa rename-pane --workspace workspace:2 "ops"
                """,
                "failed offline parser",
            ),
            (
                "mismatched alias (other valid command)",
                rename_desc,
                """
                Usage: programa rename-workspace [--workspace <id|ref>] [--] <title>

                Rename a workspace.

                Example:
                  programa rename-tab --workspace workspace:2 "ops"
                """,
                "targets 'rename-tab'",
            ),
            (
                "mismatched cross-command example",
                by_name["ask"],
                """
                Usage: programa ask <question> <option> <option>

                Ask the owner to decide.

                Examples:
                  programa ask "Merge?" "Yes" "No"
                  programa close-ask 3F2504E0-4F89-11D3-9A0C-0305E82C3301
                """,
                "targets 'close-ask'",
            ),
            (
                "implicit send target",
                send_desc,
                """
                Usage: programa send [flags] [--] <text>

                Type text into a terminal surface. Distinguish typing from Enter, prompt-agent, and close-workspace.
                Guards: --force (draft_in_progress), --answer-prompt (agent_awaiting_approval).

                Examples:
                  Type text only (does not press Enter):
                    programa send "echo hello"
                  Type text and press Enter:
                    programa send --surface surface:2 "ls -la\\n"
                """,
                "implicit target",
            ),
            (
                "implicit send-key target",
                send_key_desc,
                """
                Usage: programa send-key [flags] [--] <key>

                Send one key event (press Enter). Distinguish typing, prompt-agent, and close-workspace.
                Guards: --force (draft_in_progress), --answer-prompt (agent_awaiting_approval).

                Example:
                  Press Enter to submit:
                    programa send-key enter
                """,
                "implicit target",
            ),
            (
                "mislabeled submission (typing-only labeled as executing)",
                send_desc,
                """
                Usage: programa send [flags] [--] <text>

                Type text into a terminal surface. Distinguish typing from Enter, prompt-agent, and close-workspace.
                Guards: --force (draft_in_progress), --answer-prompt (agent_awaiting_approval).

                Examples:
                  Executes the command:
                    programa send --surface surface:2 "echo hello"
                  Presses Enter:
                    programa send --surface surface:2 "ls -la\\n"
                """,
                "mislabeled submission",
            ),
            (
                "mislabeled submission (newline labeled as not pressing Enter)",
                send_desc,
                """
                Usage: programa send [flags] [--] <text>

                Type text into a terminal surface. Distinguish typing from Enter, prompt-agent, and close-workspace.
                Guards: --force (draft_in_progress), --answer-prompt (agent_awaiting_approval).

                Examples:
                  Type text only (does not press Enter):
                    programa send --surface surface:2 "echo hello"
                  Type text only (does not press Enter):
                    programa send --surface surface:2 "ls -la\\n"
                """,
                "mislabeled submission",
            ),
            (
                "mislabeled submission (send-key enter labeled as not submitting)",
                send_key_desc,
                """
                Usage: programa send-key [flags] [--] <key>

                Send one key event (press Enter). Distinguish typing, prompt-agent, and close-workspace.
                Guards: --force (draft_in_progress), --answer-prompt (agent_awaiting_approval).

                Example:
                  Types text only; does not submit:
                    programa send-key --surface surface:2 enter
                """,
                "mislabeled submission",
            ),
            (
                "mislabeled submission (prompt-agent labeled as not pressing Enter)",
                prompt_desc,
                """
                Usage: programa prompt-agent [flags] [--] <text>

                Submit a prompt (+ Enter) to an agent. Distinguish typing, send-key, and close-workspace.
                Guards: --force (draft_in_progress), --answer-prompt (agent_awaiting_approval).

                Example:
                  Types only; does not press Enter:
                    programa prompt-agent --surface surface:2 "review diff"
                """,
                "mislabeled submission",
            ),
        ]

        for fixture_name, desc, fixture_help, expected_needle in fail_fixtures:
            fixture_errors = audit_command_help(desc, fixture_help, parse_fn)
            joined = "; ".join(fixture_errors)
            check(
                bool(fixture_errors) and expected_needle.lower() in joined.lower(),
                f"fail fixture {fixture_name!r} did not fail with {expected_needle!r}: errors={fixture_errors!r}",
            )

        # 6. Confirm zero writes or socket artifacts in the disposable home.
        after_tree = snapshot_tree(home)
        check(
            after_tree == baseline_tree,
            f"offline help/parser checks wrote to disposable home: before={baseline_tree!r} after={after_tree!r}",
        )

    if failures:
        print(f"FAIL: {len(failures)} CLI help/example verification failure(s):")
        for failure in failures:
            print(f"- {failure}")
        return 1

    print(f"PASS: verified piped/terminal help, examples, and fail fixtures for {len(descriptors)} CLI descriptors")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
