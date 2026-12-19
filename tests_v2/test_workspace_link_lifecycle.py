"""Run only on a fresh GitHub-hosted macOS VM with the CI Debug artifact.

Use --app <absolute path to Programa DEV.app> --disposable-vm. Run last,
before the display is removed and the VM is discarded.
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
import uuid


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
    from test_restored_scrollback_survives_relaunch import CHILD, eventually, processes, require, rpc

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
    # Another lifecycle fixture may have left a detached escrow holder.
    # It shares the executable but never registers a UI with LaunchServices.
    def is_holder(pid):
        result = subprocess.run(["/bin/ps", "-ww", "-p", str(pid), "-o", "args="],
                                capture_output=True, text=True, timeout=5)
        if result.returncode == 1 and pid not in processes():
            return None
        result.check_returncode()
        return "--session-escrow-holder" in result.stdout.split()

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
        current = None
        window_id = None
        heartbeats = {}
        pane_roots = {}
        owned = {}

        def peer(path):
            with socket.socket(socket.AF_UNIX) as conn:
                conn.settimeout(2)
                conn.connect(str(path))
                return struct.unpack("i", conn.getsockopt(0, 2, 4))[0]

        def check_server():
            require(current.poll() is None, "Fixture app exited")
            require(peer(control) == current.pid, "Socket belongs to another process")
            return True

        def call(method, params=None):
            check_server()
            return rpc(control, method, params)

        def registered():
            windows = call("window.list")["windows"]
            require(len(windows) <= 1, "Unexpected extra window at startup")
            return windows[0]["id"] if windows else None

        def launch(reference=None):
            nonlocal current, window_id
            listener = f"socket.listener start path={control} "
            previous_starts = log.read_text().count(listener) if log.exists() else 0
            command = [str(executable), "-socketControlMode", "full",
                       "-sessionPersistScrollback", "YES", "-programaWelcomeShown", "YES"]
            if reference is not None:
                command.append(f"programa-dev://workspace/{reference}")
            current = subprocess.Popen(command,
                                       env=env, cwd=root, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            eventually("socket owned by fixture", check_server)
            identity = call("system.identify")
            require(identity["socket_path"] == str(control) and
                    identity["build"]["source_fingerprint"] == fingerprint, "Wrong instance")
            window_id = eventually("registered fixture window", registered)
            eventually("fixture diagnostics active", lambda: log.read_text().count(listener) > previous_starts,
                       timeout=5)

        def stop():
            if current is not None and current.poll() is None:
                current.kill()
                current.wait(timeout=10)

        def workspace_rows():
            result = call("workspace.list", {"window_id": window_id})
            require(result["window_id"] == window_id, "Workspace manager changed windows")
            return result["workspaces"]

        def live():
            require(registered() == window_id, "Original window missing or replaced")
            rows = workspace_rows()
            ids = [r["id"].lower() for r in rows]
            panels = [[s["id"].lower() for s in call("surface.list", {"workspace_id": w})["surfaces"]]
                      for w in ids]
            return ids, panels, [i for i, row in enumerate(rows) if row["selected"]]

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

        def ready_for_link():
            windows = call("window.list")["windows"]
            require(len(windows) == 1 and windows[0]["id"] == window_id, "Original window missing before URL")
            require(windows[0]["workspace_count"] == 3, "Workspace count changed before URL")
            if not windows[0]["visible"]:
                return False
            selected, = [row["id"] for row in workspace_rows() if row["selected"]]
            surfaces = call("surface.health", {"workspace_id": selected})["surfaces"]
            return len(surfaces) == 1 and surfaces[0]["type"] == "terminal" and surfaces[0]["in_window"] is True

        def open_reference(reference):
            verify_children()
            eventually("visible fixture window and attached terminal before URL", ready_for_link, timeout=15)
            marker = f"workspace.link pid={current.pid} bundle={bundle} windows=1"
            delivery = f"workspace.delivery pid={current.pid} "
            before = log.read_text()
            check_server()
            subprocess.run(["/usr/bin/open", "-a", str(app), f"programa-dev://workspace/{reference}"],
                           check=True, timeout=10, env=env)
            try:
                eventually("link received by original process",
                           lambda: log.read_text().count(marker + "\n") > before.count(marker + "\n"), timeout=15)
            except RuntimeError:
                print(f"Link probe pid={current.pid} exit={current.poll()}", file=sys.stderr)
                try:
                    after = log.read_text()
                    for stage in (delivery + "urls=", delivery + "parsed=true",
                                  f"workspace.link pid={current.pid} bundle={bundle} windows="):
                        print(f"{stage} records={after.count(stage) - before.count(stage)}", file=sys.stderr)
                except (OSError, UnicodeError) as error:
                    print(f"Delivery log unavailable: {type(error).__name__}", file=sys.stderr)
                try:
                    print(f"Original socket owner={peer(control) == current.pid}", file=sys.stderr)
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

        def check_missing(expected, references):
            ids, panels, selection = expected
            selected, = selection
            open_reference(uuid.uuid4())
            # Keep the nonblocking sheet open until the controlled crash.
            # Never send desktop-wide keystrokes to dismiss it.
            require(live() == expected, "Missing link changed live state")
            # Require an autosave that cannot have come from before the URL.
            marker = "Link check " + uuid.uuid4().hex
            call("workspace.rename", {"workspace_id": ids[selected], "title": marker})
            actual = eventually("post-link autosave", lambda: saved(marker), timeout=100)
            require(actual == (references, panels, selection), "Missing link changed saved state")
            require(live() == expected, "Workspace tree changed while saving")
            verify_children()

        def deadline_reached(_signum, _frame):
            raise RuntimeError("Workspace lifecycle exceeded the fixture deadline")

        # Reserve time for teardown even when multiple autosaves are slow.
        signal.signal(signal.SIGALRM, deadline_reached)
        signal.alarm(600)
        try:
            launch()
            eventually("bootstrap workspace", lambda: len(workspace_rows()) == 1)
            for _ in range(2):
                nonce = uuid.uuid4().hex
                work = root / nonce
                work.mkdir()
                created = call("workspace.create", {
                    "window_id": window_id,
                    "initial_command": shlex.join([sys.executable, "-u", str(child), str(work), nonce]),
                    "working_directory": str(work),
                })
                path = work / "heartbeat.json"
                beat = eventually("synthetic child", lambda: json.loads(path.read_text()))
                require(beat["nonce"] == nonce, "Unknown heartbeat")
                pid = beat["pid"]
                surface = created["surface_id"].lower()
                root_pid = eventually("isolated escrow", lambda: escrow(surface))
                table = processes()
                parent = table[pid][0]
                while parent > 1 and parent != root_pid:
                    parent = table.get(parent, (1, None))[0]
                require(root_pid > 1 and parent == root_pid, "Heartbeat outside this pane")
                heartbeats[path] = (nonce, pid, table[pid][1])
                owned[pid] = table[pid][1]
                pane_roots[surface] = root_pid
            refs, panels, selected = live()
            require(len(set(refs)) == 3 and all(len(p) == 1 for p in panels)
                    and len(selected) == 1, "Expected three single-pane workspaces")
            target = (selected[0] + 1) % 3
            expected = (refs, panels, [target])
            open_reference(refs[target])
            eventually("valid link selects the existing workspace", lambda: live() == expected)
            # A second launch must forward its own target and leave the first PID alive.
            target = (target + 1) % 3
            expected = (refs, panels, [target])
            subprocess.run([str(executable), f"programa-dev://workspace/{refs[target]}"],
                           check=True, timeout=15, env=env, cwd=root)
            eventually("second launch forwards the target", lambda: live() == expected)
            eventually("autosaved three workspaces", lambda: saved() == expected, timeout=100)
            verify_children()
            check_missing(expected, refs)
            stop()
            verify_children()
            # Choose a different reference so restoring only the saved selection fails.
            target = (target + 1) % 3
            launch(refs[target])
            def restored_target():
                ids, _, chosen = live()
                return len(ids) == 3 and chosen == [target] and log.exists() and (
                    f"workspace.link pid={current.pid} bundle={bundle} windows=1\n" in log.read_text())
            eventually("cold link selects from the restored session", restored_target)
            restored, new_panels, selection = live()
            require(selection == [target] and all(len(p) == 1 for p in new_panels)
                    and restored != refs, "Expected restored workspace instances")
            eventually("restored references and panes",
                       lambda: saved() == (refs, new_panels, [target]), timeout=100)
            require(len(pane_roots) == 2 and set(pane_roots) <= {p[0] for p in panels},
                    "Missing synthetic panes")
            for workspace, old, new in zip(restored, panels, new_panels):
                if old[0] in pane_roots:
                    call("workspace.select", {"workspace_id": workspace})
                    eventually("restored pane bound to original child",
                               lambda: escrow(new[0]) == pane_roots[old[0]])
            call("workspace.select", {"workspace_id": restored[target]})
            eventually("restored selection saved",
                       lambda: saved() == (refs, new_panels, [target]), timeout=100)
            check_missing((restored, new_panels, selection), refs)
        finally:
            signal.alarm(0)
            original_error = sys.exc_info()[0] is not None
            errors = []

            if original_error and current is not None:
                # Only expose fixed event names and counters from this process.
                trace = re.compile(
                    rf"^\S+ workspace\.(?:window|link) pid={current.pid} "
                    rf"(event=(?:register|reindex|orphan|displace|willClose|configure|delivery|dispose) "
                    rf"windows=\d+ workspaces=\d+ socketTabs=\d+ registered=(?:true|false)"
                    rf"|bundle={re.escape(bundle)} windows=\d+)$", re.MULTILINE)
                try:
                    for event in trace.findall(log.read_text())[-30:]:
                        print(f"Window trace {event}", file=sys.stderr)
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

            def terminate(pid, started):
                if processes().get(pid, (None, None))[1] == started:
                    try:
                        os.kill(pid, signal.SIGTERM)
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

            cleanup("stop app", stop)
            cleanup("identify holder", remember_holder)
            for pid, started in owned.items():
                cleanup(f"terminate {pid}", terminate, pid, started)
            cleanup("wait for exit", eventually, "fixture child and holder cleanup", stopped, 10)
            for pid in sorted(survivors):
                role = "child" if any(pid == beat[1] for beat in heartbeats.values()) else "holder"
                print(f"Fixture {role} pid={pid} still present", file=sys.stderr)
            for path in (control, holder):
                cleanup(f"remove {path.name}", remove_socket, path)
            if errors:
                message = "Fixture cleanup incomplete: " + "; ".join(errors)
                if original_error:
                    print(message, file=sys.stderr)
                else:
                    raise RuntimeError(message)

    print("PASS: valid and missing links, three workspaces, two live children, crash recovery")


if __name__ == "__main__":
    main()
