"""Observe startup of the two package.sh fixtures in an isolated macOS account."""
import argparse
import json
import os
from pathlib import Path
import plistlib
import signal
import socket
import subprocess
import tempfile
import time
import uuid


def ping(path):
    try:
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as client:
            client.settimeout(2)
            client.connect(str(path))
            client.sendall(b'{"id":1,"method":"system.ping","params":{}}\n')
            with client.makefile('rb') as response:
                return json.loads(response.readline(4096)).get('ok') is True
    except (OSError, ValueError, AttributeError):
        return False

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("fixture_root", type=Path)
parser.add_argument("--seconds", type=int, default=15, choices=range(1, 61), metavar="1-60")
parser.add_argument("--container-socket", action="store_true",
                    help="try a short, unique socket path inside the sandboxed app container")
arguments = parser.parse_args()
scratch = arguments.fixture_root.resolve()
for tag, label in (("store-control", "Programa App Sandbox Control"), ("store-spike", "Programa App Sandbox Spike")):
    app = scratch / f"{label}.app" / "Contents"
    plist = plistlib.loads((app / "Info.plist").read_bytes())
    if plist.get("CFBundleIdentifier") != f"com.darkroom.programa.debug.{tag}":
        raise SystemExit(f"Unexpected bundle identity: {app}")
    exe = app / "MacOS" / plist["CFBundleExecutable"]
    socket_path = Path("/tmp") / f"programa-debug-{tag}.sock"
    if arguments.container_socket:
        directory = Path("/tmp")
        if tag == "store-spike":
            directory = Path.home() / "Library" / "Containers" / plist["CFBundleIdentifier"] / "Data"
            if not directory.is_dir():
                raise SystemExit("Start the sandboxed fixture once to initialize its app container")
        socket_path = directory / f"p-{uuid.uuid4().hex[:8]}.sock"
        if len(os.fsencode(socket_path)) >= 104:
            raise SystemExit("The app container socket path does not fit sockaddr_un")
    if socket_path.exists():
        raise SystemExit(f"Refusing to use existing socket: {socket_path}")
    home = Path(tempfile.mkdtemp(prefix=f"{tag}-", dir=scratch))
    log = home / "startup.log"
    env = {"HOME": str(home), "CFFIXED_USER_HOME": str(home), "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
           "SHELL": "/bin/sh", "ZDOTDIR": str(home), "PROGRAMA_TAG": tag,
           "PROGRAMA_DISABLE_SESSION_RESTORE": "1", "PROGRAMA_PANE_LAUNCHD": "0", "TMPDIR": str(home)}
    if arguments.container_socket:
        env.update(PROGRAMA_ALLOW_SOCKET_OVERRIDE="1", PROGRAMA_SOCKET_PATH=str(socket_path))
    with log.open("wb") as output:
        process = subprocess.Popen([str(exe), "-socketControlMode", "automation", "-programaWelcomeShown", "YES"],
                                   cwd=home, env=env, stdin=subprocess.DEVNULL, stdout=output, stderr=subprocess.STDOUT,
                                   start_new_session=True)
        stop = time.monotonic() + arguments.seconds
        while process.poll() is None and not socket_path.exists() and time.monotonic() < stop:
            time.sleep(.10)
        socket_exists = socket_path.exists()
        print(f"{tag}: exit={process.poll()} socket={socket_exists} ping={socket_exists and ping(socket_path)} log={log}")
        if process.poll() is None:
            try:
                os.killpg(process.pid, signal.SIGTERM)
                process.wait(timeout=2)
            except ProcessLookupError:
                process.wait()
            except subprocess.TimeoutExpired:
                os.killpg(process.pid, signal.SIGKILL)
                process.wait()
