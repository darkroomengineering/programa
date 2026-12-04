"""Observe startup of the two package.sh fixtures in an isolated macOS account."""
import argparse
import os
from pathlib import Path
import plistlib
import signal
import subprocess
import tempfile
import time

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("fixture_root", type=Path)
parser.add_argument("--seconds", type=int, default=15, choices=range(1, 61), metavar="1-60")
arguments = parser.parse_args()
scratch = arguments.fixture_root.resolve()
for tag, label in (("store-control", "Programa App Sandbox Control"), ("store-spike", "Programa App Sandbox Spike")):
    app = scratch / f"{label}.app" / "Contents"
    plist = plistlib.loads((app / "Info.plist").read_bytes())
    if plist.get("CFBundleIdentifier") != f"com.darkroom.programa.debug.{tag}":
        raise SystemExit(f"Unexpected bundle identity: {app}")
    exe = app / "MacOS" / plist["CFBundleExecutable"]
    socket = Path("/tmp") / f"programa-debug-{tag}.sock"
    if socket.exists():
        raise SystemExit(f"Refusing to use existing socket: {socket}")
    home = Path(tempfile.mkdtemp(prefix=f"{tag}-", dir=scratch))
    log = home / "startup.log"
    env = {"HOME": str(home), "CFFIXED_USER_HOME": str(home), "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
           "SHELL": "/bin/sh", "ZDOTDIR": str(home), "PROGRAMA_TAG": tag,
           "PROGRAMA_DISABLE_SESSION_RESTORE": "1", "PROGRAMA_PANE_LAUNCHD": "0", "TMPDIR": str(home)}
    with log.open("wb") as output:
        process = subprocess.Popen([str(exe), "-socketControlMode", "automation", "-programaWelcomeShown", "YES"],
                                   cwd=home, env=env, stdin=subprocess.DEVNULL, stdout=output, stderr=subprocess.STDOUT,
                                   start_new_session=True)
        stop = time.monotonic() + arguments.seconds
        while process.poll() is None and not socket.exists() and time.monotonic() < stop:
            time.sleep(.10)
        print(f"{tag}: exit={process.poll()} socket={socket.exists()} log={log}")
        if process.poll() is None:
            try:
                os.killpg(process.pid, signal.SIGTERM)
                process.wait(timeout=2)
            except ProcessLookupError:
                process.wait()
            except subprocess.TimeoutExpired:
                os.killpg(process.pid, signal.SIGKILL)
                process.wait()
