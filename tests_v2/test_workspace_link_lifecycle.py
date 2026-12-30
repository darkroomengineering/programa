"""Run only on a fresh GitHub-hosted macOS VM with the CI Debug artifact.

Use --app <absolute path to Programa DEV.app> --disposable-vm. Run last,
before the display is removed and the VM is discarded.

Each case starts with three workspaces running synthetic agents. Valid and
missing workspace links arrive while the app runs and at cold launch after a
crash. Separate file and folder opens must add one workspace in the running
app's original window and preserve the saved workspaces and agents.
"""

import argparse
import json
import os
from pathlib import Path
import plistlib
import re
import shlex
import signal
import socket
import struct
import subprocess
import sys
import tempfile
import time
import traceback
import uuid

DEFAULTS = ["-socketControlMode", "full", "-sessionPersistScrollback", "YES", "-programaWelcomeShown", "YES"]


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--app", type=Path, required=True)
    parser.add_argument("--disposable-vm", action="store_true", required=True)
    args = parser.parse_args()
    if not (sys.platform == "darwin" and os.getenv("CI") == "true"
            and os.getenv("GITHUB_ACTIONS") == "true"
            and os.getenv("FIXTURE_RUNNER") == "github-hosted"
            and os.getenv("GITHUB_REPOSITORY") == "darkroomengineering/programa"
            and not any(k.startswith("PROGRAMA_") and k.endswith(
                ("SOCKET", "SOCKET_PATH", "WORKSPACE_ID", "SURFACE_ID", "PANEL_ID", "TAB_ID")
            ) for k in os.environ)):
        raise SystemExit("Requires a disposable hosted macOS runner outside Programa")
    repo = Path(os.environ["GITHUB_WORKSPACE"]).resolve(strict=True)
    sys.path.insert(0, str(repo / "tests_v2"))
    from test_restored_scrollback_survives_relaunch import require

    app = args.app.resolve(strict=True)
    require(args.app.is_absolute() and app.is_relative_to(repo) and app.name == "Programa DEV.app",
            "Expected CI Debug artifact inside checkout")
    info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
    bundle = info["CFBundleIdentifier"]
    require(bundle == "com.darkroom.programa.debug", "Unexpected bundle")
    schemes = [s for entry in info["CFBundleURLTypes"] for s in entry["CFBundleURLSchemes"]]
    require(schemes == ["programa-dev"], "Requires a Debug-only URL scheme")
    executable = (app / "Contents/MacOS" / info["CFBundleExecutable"]).resolve(strict=True)
    require(executable.is_relative_to(app), "Unexpected Debug executable")
    fingerprint = subprocess.check_output([str(repo / "scripts/source-fingerprint.sh"), str(repo)],
                                          text=True, timeout=30).strip()
    require(fingerprint and fingerprint == info.get("ProgramaSourceFingerprint"), "Stale build")

    # Allow for teardown within the 12-minute step. Each path gets two minutes
    # even if the link case uses its entire six minutes.
    failed = []
    for case, timeout in (("links", 360), ("file", 120), ("folder", 120)):
        try:
            result = _run_fixture(case, app, bundle, executable, fingerprint, timeout)
        except Exception as error:
            failed.append(case)
            # Exception values can contain launch arguments, paths or RPC payloads.
            print(f"FAIL: {case} ({type(error).__name__})", file=sys.stderr)
            traceback.print_tb(error.__traceback__)
        else:
            print(f"PASS: {result}", flush=True)
    if failed:
        raise SystemExit("Failed workspace lifecycle cases: " + ", ".join(failed))


def _run_fixture(case, app, bundle, executable, fingerprint, timeout):
    from test_restored_scrollback_survives_relaunch import CHILD, eventually, processes, require, rpc

    def arguments(pid):
        result = subprocess.run(["/bin/ps", "-ww", "-p", str(pid), "-o", "args="],
                                capture_output=True, text=True, timeout=5)
        if result.returncode == 1 and pid not in processes():
            return None
        result.check_returncode()
        return result.stdout.strip()

    def started_at(pid):
        result = subprocess.run(["/bin/ps", "-p", str(pid), "-o", "lstart="],
                                capture_output=True, text=True, timeout=5)
        return " ".join(result.stdout.split()) or None

    # Another lifecycle fixture may have left a detached escrow holder.
    # It shares the executable but never registers a UI with LaunchServices.
    def is_holder(pid):
        command = arguments(pid)
        return None if command is None else "--session-escrow-holder" in command.split()

    def runs_app(command):
        # ps prints the bare executable path for a copy started without arguments.
        return command is not None and (command == str(executable) or command.startswith(str(executable) + " "))

    matches = subprocess.run(["/usr/bin/pgrep", "-x", "Programa( DEV.*)?"],
                             capture_output=True, text=True, timeout=5)
    require(matches.returncode in (0, 1) and all(is_holder(int(pid)) is not False for pid in matches.stdout.split()),
            "Cannot confirm an empty desktop")
    previous = processes()
    tag = "ci-link-" + uuid.uuid4().hex[:10]
    control = Path("/tmp") / f"programa-debug-{tag}.sock"
    holder = Path(tempfile.gettempdir()) / f"{control.stem}-escrow-v2.sock"
    # SessionEscrowClient reserves a byte for the terminating NUL in sun_path.
    if len(os.fsencode(holder)) >= 104:
        holder = control.with_name(holder.name)
    require(not any(os.path.lexists(p) for p in (control, holder)), "Fixture socket collision")
    with tempfile.TemporaryDirectory(prefix="programa-link-") as directory:
        root = Path(directory)
        home = root / "home"
        home.mkdir()
        log = root / "diagnostics.log"
        support = home / "Library/Application Support/programa"
        snapshot = support / f"session-{bundle}.json"
        child = root / "child.py"
        child.write_text(CHILD)
        env = {k: v for k, v in os.environ.items() if k in (
            "PATH", "USER", "LOGNAME", "TMPDIR", "LANG", "SHELL", "__CF_USER_TEXT_ENCODING")}
        env.update(HOME=str(home), CFFIXED_USER_HOME=str(home), PROGRAMA_TAG=tag,
                   PROGRAMA_DIAGNOSTICS_LOG=str(log))
        # The app under test: pid, start time, and the Popen handle when this script spawned it.
        current = None
        window_id = None
        heartbeats = {}
        roots = []
        owned = {}

        def link(reference):
            return f"programa-dev://workspace/{reference}"

        def peer(path):
            with socket.socket(socket.AF_UNIX) as conn:
                conn.settimeout(2)
                conn.connect(str(path))
                return struct.unpack("i", conn.getsockopt(0, 2, 4))[0]

        def alive():
            pid, started, process = current
            if process is not None and process.poll() is not None:
                return False
            return started_at(pid) == started

        def check_server():
            require(alive(), "Fixture app exited")
            require(peer(control) == current[0], "Socket belongs to another process")
            return True

        def call(method, params=None):
            check_server()
            return rpc(control, method, params)

        def registered():
            windows = call("window.list")["windows"]
            require(len(windows) <= 1, f"Unexpected extra window: workspaces={[w['workspace_count'] for w in windows]}")
            return windows[0]["id"] if windows else None

        def log_text():
            # The app rotates the log once it passes 2 MiB.
            return "".join(path.read_text() for path in (log.with_name(log.name + ".1"), log) if path.exists())

        def link_marker():
            return f"workspace.link pid={current[0]} bundle={bundle} windows=1\n"

        def require_single_window():
            # A second SwiftUI window can take over the first one's id and workspaces.
            reindex = rf"^\S+ workspace\.window pid={current[0]} event=reindex "
            require(re.search(reindex, log_text(), re.MULTILINE) is None, "Opened a second main window")

        def attach(pid, process):
            nonlocal current, window_id
            started = started_at(pid)
            require(started is not None, "Fixture app exited during launch")
            current = (pid, started, process)
            eventually("socket owned by fixture", check_server)
            identity = call("system.identify")
            require(identity["socket_path"] == str(control) and
                    identity["build"]["source_fingerprint"] == fingerprint, "Wrong instance")
            window_id = eventually("registered fixture window", registered)
            # Later checks read this log, so this process must be writing to it.
            registration = f"workspace.window pid={pid} event=register "
            eventually("fixture diagnostics active", lambda: registration in log_text(), timeout=5)

        def launch(reference=None):
            command = [str(executable), *DEFAULTS]
            if reference is not None:
                command.append(link(reference))
            process = subprocess.Popen(command, env=env, cwd=root,
                                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            attach(process.pid, process)

        def ls_instances():
            # LaunchServices sends a link to one of these processes instead of launching the app.
            found = subprocess.run(["/usr/bin/lsappinfo", "find", f"bundleid={bundle}"],
                                   capture_output=True, text=True, timeout=5, check=True).stdout
            instances = []
            for asn in re.findall(r"ASN:0x[0-9a-f]+-0x[0-9a-f]+", found):
                info = subprocess.run(["/usr/bin/lsappinfo", "info", "-only", "pid", asn],
                                      capture_output=True, text=True, timeout=5).stdout
                pid = re.search(r"\bpid\s*=\s*(\d+)", info)
                instances.append(int(pid.group(1)) if pid else None)
            return instances

        def report_ls_instances():
            instances = ls_instances()
            holders = sum(1 for pid in instances if pid is not None and is_holder(pid))
            print(f"LaunchServices instances={len(instances)} holders={holders}", file=sys.stderr)

        def launch_through_launchservices(reference):
            # A link opened while no copy runs launches the app and delivers the URL as an event.
            try:
                eventually("LaunchServices released the stopped app", lambda: not ls_instances(), timeout=10)
            except RuntimeError:
                report_ls_instances()
                raise
            command = ["/usr/bin/open", "-a", str(app)]
            for key, value in env.items():
                command += ["--env", f"{key}={value}"]
            subprocess.run([*command, link(reference), "--args", *DEFAULTS],
                           check=True, timeout=30, env=env, cwd=root)

            def launched():
                pid = peer(control)
                command = arguments(pid)
                require(pid > 1 and pid not in previous and runs_app(command)
                        and "--session-escrow-holder" not in command.split(), "Unexpected socket owner")
                return pid

            try:
                pid = eventually("app launched by LaunchServices", launched)
            except RuntimeError:
                report_ls_instances()
                raise
            attach(pid, None)

        def stop():
            if current is None:
                return
            pid, started, process = current
            if process is not None:
                if process.poll() is None:
                    process.kill()
                process.wait(timeout=10)
            elif started_at(pid) == started:
                try:
                    os.kill(pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
            eventually("fixture app exit", lambda: started_at(pid) != started, timeout=10)

        def workspace_rows():
            result = call("workspace.list", {"window_id": window_id})
            require(result["window_id"] == window_id, "Workspace manager changed windows")
            return result["workspaces"]

        def surfaces(workspace):
            return [s["id"].lower() for s in call("surface.list", {"workspace_id": workspace})["surfaces"]]

        def live():
            require(registered() == window_id, "Original window missing or replaced")
            rows = workspace_rows()
            ids = [r["id"].lower() for r in rows]
            return ids, [surfaces(w) for w in ids], [i for i, row in enumerate(rows) if row["selected"]]

        def saved(marker=None):
            windows = json.loads(snapshot.read_text())["windows"]
            if len(windows) != 1:
                return None
            manager = windows[0]["tabManager"]
            rows = manager["workspaces"]
            if marker is not None and not any(r.get("customTitle") == marker for r in rows):
                return None
            return ([r["referenceID"].lower() for r in rows],
                    [[p["id"].lower() for p in r["panels"]] for r in rows],
                    [manager["selectedWorkspaceIndex"]])

        def ready_for_open():
            windows = call("window.list")["windows"]
            require(len(windows) == 1 and windows[0]["id"] == window_id, "Original window missing before open")
            require(windows[0]["workspace_count"] == 3, "Workspace count changed before open")
            if not windows[0]["visible"]:
                return False
            selected, = [row["id"] for row in workspace_rows() if row["selected"]]
            health = call("surface.health", {"workspace_id": selected})["surfaces"]
            return len(health) == 1 and health[0]["type"] == "terminal" and health[0]["in_window"] is True

        def open_reference(reference):
            verify_children()
            eventually("visible fixture window and attached terminal before URL", ready_for_open, timeout=15)
            marker = link_marker()
            delivery = f"workspace.delivery pid={current[0]} "
            before = log_text()
            check_server()
            subprocess.run(["/usr/bin/open", "-a", str(app), link(reference)],
                           check=True, timeout=10, env=env)
            try:
                eventually("link received by original process",
                           lambda: log_text().count(marker) > before.count(marker), timeout=15)
            except RuntimeError:
                print(f"Link probe pid={current[0]} alive={alive()}", file=sys.stderr)
                try:
                    after = log_text()
                    for stage in (delivery + "urls=", delivery + "parsed=true",
                                  f"workspace.link pid={current[0]} bundle={bundle} windows="):
                        print(f"{stage} records={after.count(stage) - before.count(stage)}", file=sys.stderr)
                except (OSError, UnicodeError) as error:
                    print(f"Delivery log unavailable: {type(error).__name__}", file=sys.stderr)
                try:
                    print(f"Original socket owner={peer(control) == current[0]}", file=sys.stderr)
                    check_server()
                    result = call("workspace.list")
                    rows = result["workspaces"]
                    selected = any(r["selected"] and r["id"].lower() == str(reference) for r in rows)
                    print(f"Original socket live, windows={len(call('window.list')['windows'])} "
                          f"workspaces={len(rows)} original_window={result['window_id'] == window_id} "
                          f"target_selected={selected}", file=sys.stderr)
                except Exception as error:
                    print(f"Socket diagnostics unavailable: {type(error).__name__}", file=sys.stderr)
                raise
            check_server()
            require_single_window()

        def verify_children():
            after = time.time()
            for path, (nonce, pid, started) in heartbeats.items():
                def same_child():
                    value = json.loads(path.read_text())
                    require(value["nonce"] == nonce and value["pid"] == pid and
                            processes().get(pid, (None, None))[1] == started, "Child replaced")
                    return value["time"] > after
                eventually("original child heartbeat", same_child, timeout=10)

        def escrow(surface):
            path = support / "sessions" / surface.upper() / "meta.json"
            meta = json.loads(path.read_text())
            if meta.get("escrowed") and meta.get("escrowSocketPath") == str(holder):
                return meta.get("childPID")
            return None

        def adopt_child(surface, work, nonce):
            # The child is a descendant of the pane's escrowed root, so it outlives the app.
            path = work / "heartbeat.json"
            beat = eventually("synthetic child", lambda: json.loads(path.read_text()))
            require(beat["nonce"] == nonce, "Unknown heartbeat")
            pid = beat["pid"]
            root_pid = eventually("isolated escrow", lambda: escrow(surface))
            table = processes()
            parent = table[pid][0]
            while parent > 1 and parent != root_pid:
                parent = table.get(parent, (1, None))[0]
            require(root_pid > 1 and parent == root_pid, "Heartbeat outside this pane")
            heartbeats[path] = (nonce, pid, table[pid][1])
            owned[pid] = table[pid][1]
            return root_pid

        def child_command():
            nonce = uuid.uuid4().hex
            work = root / nonce
            work.mkdir()
            return shlex.join([sys.executable, "-u", str(child), str(work), nonce]), work, nonce

        def check_path_open(expected):
            ids, panels, _ = expected
            directory = root / f"{case} target"
            directory.mkdir()
            path = directory
            if case == "file":
                path = directory / "example.txt"
                path.write_text("fixture\n")

            # Allow three eight-second autosave intervals on each side of the open.
            eventually("autosaved three workspaces before open", lambda: saved() == expected, timeout=25)
            verify_children()
            eventually("visible fixture window and attached terminal before open", ready_for_open, timeout=15)
            require(live() == expected, "Workspace tree changed before open")
            subprocess.run(["/usr/bin/open", "-a", str(app), str(path)], check=True, timeout=10,
                           env=env, cwd=root, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

            def opened_workspace():
                require_single_window()
                require(registered() == window_id, "Original window missing or replaced")
                for row in workspace_rows():
                    if (row["selected"] and row["id"].lower() not in ids and row["current_directory"]
                            and directory.samefile(row["current_directory"])):
                        return row["id"].lower()
                return None

            opened = eventually(f"{case} selects a new workspace in the expected directory",
                                opened_workspace, timeout=15)
            actual = live()
            workspaces, after_panels, selection = actual
            require(len(workspaces) == 4 and [workspaces[i] for i in selection] == [opened],
                    "Expected exactly one new, selected workspace")
            originals = [(w, p) for w, p in zip(workspaces, after_panels) if w != opened]
            require(originals == list(zip(ids, panels)), "Open changed the original workspaces or panels")
            # The new workspace id cannot appear in a pre-open snapshot.
            eventually(f"autosaved original workspaces and {case} workspace", lambda: saved() == actual, timeout=25)
            require(live() == actual, "Workspace tree changed while saving")
            require_single_window()
            require([escrow(pane) for pane, in panels] == roots, "Open replaced an agent's escrowed shell")
            verify_children()

        def check_missing(expected):
            ids, panels, selection = expected
            open_reference(uuid.uuid4())
            # Keep the nonblocking sheet open until the controlled crash.
            # Never send desktop-wide keystrokes to dismiss it.
            require(live() == expected, "Missing link changed live state")
            # Require an autosave that cannot have come from before the URL.
            marker = "Link check " + uuid.uuid4().hex
            call("workspace.rename", {"workspace_id": ids[selection[0]], "title": marker})
            actual = eventually("post-link autosave", lambda: saved(marker), timeout=100)
            require(actual == (refs, panels, selection), "Missing link changed saved state")
            require(live() == expected, "Workspace tree changed while saving")
            require_single_window()
            verify_children()

        def relaunch(start, selection):
            # A controlled crash, then a cold launch that carries a link.
            stop()
            verify_children()
            start()

            def restored():
                ids, panels, chosen = live()
                return (len(ids) == 3 and chosen == [selection] and link_marker() in log_text()
                        and (ids, panels, chosen))
            ids, panels, _ = eventually("link handled after the restored session", restored)
            require(all(len(p) == 1 for p in panels) and not set(ids) & set(refs),
                    "Expected restored workspace instances")
            # Restore revives each pane under a new id, bound to the same escrowed shell.
            for workspace, (pane,), root_pid in zip(ids, panels, roots):
                call("workspace.select", {"workspace_id": workspace})
                eventually("restored pane bound to original child", lambda: escrow(pane) == root_pid)
            call("workspace.select", {"workspace_id": ids[selection]})
            # Require an autosave by the restored instance itself.
            marker = "Relaunch check " + uuid.uuid4().hex
            call("workspace.rename", {"workspace_id": ids[selection], "title": marker})
            actual = eventually("restored session autosave", lambda: saved(marker), timeout=100)
            require(actual == (refs, panels, [selection]), "Restored session saved incorrectly")
            require(live() == (ids, panels, [selection]), "Restored tree changed while saving")
            require_single_window()
            verify_children()

        def deadline_reached(_signum, _frame):
            raise RuntimeError("Workspace lifecycle exceeded the fixture deadline")

        # Reserve time for teardown even when multiple autosaves are slow.
        signal.signal(signal.SIGALRM, deadline_reached)
        signal.alarm(timeout)
        refs = []
        try:
            launch()

            def bootstrap():
                rows = workspace_rows()
                return rows[0]["id"].lower() if len(rows) == 1 else None
            first = eventually("bootstrap workspace", bootstrap)
            first_surface = eventually("bootstrap terminal",
                                       lambda: (found := surfaces(first)) and len(found) == 1 and found[0])
            command, work, nonce = child_command()
            call("surface.send_text", {"workspace_id": first, "surface_id": first_surface, "text": command + "\n"})
            pane_roots = {first_surface: adopt_child(first_surface, work, nonce)}
            for _ in range(2):
                command, work, nonce = child_command()
                created = call("workspace.create", {
                    "window_id": window_id, "initial_command": command, "working_directory": str(work),
                })
                surface = created["surface_id"].lower()
                pane_roots[surface] = adopt_child(surface, work, nonce)
            refs, panels, selected = live()
            require(len(set(refs)) == 3 and all(len(p) == 1 for p in panels) and len(selected) == 1
                    and sorted(pane_roots) == sorted(p[0] for p in panels), "Expected three agent workspaces")
            roots = [pane_roots[pane] for pane, in panels]

            if case in ("file", "folder"):
                check_path_open((refs, panels, selected))
                return f"{case} open preserved one window, three saved workspaces and their agents"

            # A valid link while running selects the workspace in the original window.
            target = (selected[0] + 1) % 3
            expected = (refs, panels, [target])
            open_reference(refs[target])
            eventually("valid link selects the existing workspace", lambda: live() == expected)
            verify_children()
            # A second launch forwards its own target and leaves the first process alive.
            target = (target + 1) % 3
            expected = (refs, panels, [target])
            subprocess.run([str(executable), link(refs[target])],
                           check=True, timeout=15, env=env, cwd=root)
            eventually("second launch forwards the target", lambda: live() == expected)
            require_single_window()
            eventually("autosaved three workspaces", lambda: saved() == expected, timeout=100)
            verify_children()
            check_missing(expected)
            # Cold launches through LaunchServices restore the session before handling the link.
            relaunch(lambda: launch_through_launchservices(uuid.uuid4()), target)
            # Choose a different reference so restoring only the saved selection fails.
            target = (target + 1) % 3
            relaunch(lambda: launch_through_launchservices(refs[target]), target)
            # A link in the launch arguments restores first too.
            target = (target + 1) % 3
            relaunch(lambda: launch(refs[target]), target)
            # Reports whether a cold launch waited for the app's 3-second window fallback.
            print(f"Launch window fallbacks={log_text().count(' launch default window missing ')}", file=sys.stderr)
        finally:
            signal.alarm(0)
            original_error = sys.exc_info()[0] is not None
            errors = []

            if original_error and current is not None:
                # Only expose fixed event names and counters from this process.
                trace = re.compile(
                    rf"^\S+ workspace\.(?:window|link) pid={current[0]} "
                    rf"(event=(?:register|reindex|orphan|displace|willClose|configure|urlEvent|delivery|dispose) "
                    rf"windows=\d+ workspaces=\d+ socketTabs=\d+ registered=(?:true|false)"
                    rf"|bundle={re.escape(bundle)} windows=\d+)$", re.MULTILINE)
                try:
                    for event in trace.findall(log_text())[-30:]:
                        print(f"Window trace {event}", file=sys.stderr)
                    rotated, active = (p.stat().st_size if p.exists() else 0
                                       for p in (log.with_name(log.name + ".1"), log))
                    print(f"Diagnostics log bytes rotated={rotated} active={active}", file=sys.stderr)
                except (OSError, UnicodeError) as error:
                    print(f"Window trace unavailable: {type(error).__name__}", file=sys.stderr)

            def cleanup(label, operation, *args):
                try:
                    operation(*args)
                except Exception as error:
                    errors.append(f"{label}: {type(error).__name__}: {error}")

            # The detached holder retains the PTYs after a crash. Only stop the
            # new holder on the fixture's private socket, never a process group.
            def remember_holder():
                try:
                    pid = peer(holder)
                except (FileNotFoundError, ConnectionRefusedError):
                    return
                require(pid > 1 and pid not in previous, "Unknown escrow holder")
                entry = processes().get(pid)
                if entry is None:
                    return
                verified = is_holder(pid)
                if verified is None:
                    return
                require(verified, "Unexpected process on escrow socket")
                owned[pid] = entry[1]

            def send(pid, started, signum):
                if processes().get(pid, (None, None))[1] == started:
                    try:
                        os.kill(pid, signum)
                    except ProcessLookupError:
                        pass

            survivors = set()

            def stopped():
                table = processes()
                survivors.clear()
                survivors.update(pid for pid, started in owned.items()
                                 if table.get(pid, (None, None))[1] == started)
                return not survivors

            def remove_socket(path):
                if path.is_socket():
                    path.unlink(missing_ok=True)

            def stop_unattached():
                # LaunchServices may have started a copy the fixture never attached to. Only a
                # copy on the fixture's private socket is the fixture's; any other is reported.
                try:
                    pid = peer(control)
                except OSError:
                    return
                if current is not None and pid == current[0]:
                    return
                started = started_at(pid)
                command = arguments(pid)
                require(pid not in previous and started is not None and runs_app(command),
                        "Unknown process on fixture socket")
                send(pid, started, signal.SIGKILL)
                eventually("unattached app exit", lambda: started_at(pid) != started, 10)

            def role(pid):
                return "child" if any(pid == beat[1] for beat in heartbeats.values()) else "holder"

            def wait_or_kill():
                try:
                    eventually("fixture child and holder exit", stopped, 5)
                except RuntimeError:
                    # The holder can start with SIGTERM blocked, inherited from the app thread that spawned it.
                    for pid in sorted(survivors):
                        print(f"Fixture {role(pid)} pid={pid} ignored SIGTERM", file=sys.stderr)
                        send(pid, owned[pid], signal.SIGKILL)
                    eventually("fixture child and holder cleanup", stopped, 10)

            cleanup("stop app", stop)
            cleanup("stop unattached app", stop_unattached)
            cleanup("identify holder", remember_holder)
            for pid, started in owned.items():
                cleanup(f"terminate {pid}", send, pid, started, signal.SIGTERM)
            cleanup("wait for exit", wait_or_kill)
            for pid in sorted(survivors):
                print(f"Fixture {role(pid)} pid={pid} still present", file=sys.stderr)
            for path in (control, holder):
                cleanup(f"remove {path.name}", remove_socket, path)
            if errors:
                message = "Fixture cleanup incomplete: " + "; ".join(errors)
                if original_error:
                    print(message, file=sys.stderr)
                else:
                    raise RuntimeError(message)

    return "three agent workspaces survive valid and missing links while running and at cold launch"


if __name__ == "__main__":
    main()
