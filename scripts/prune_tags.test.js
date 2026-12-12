"use strict";

const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const net = require("node:net");
const path = require("node:path");
const { once } = require("node:events");
const { execFileSync, spawn } = require("node:child_process");

function fixture(t) {
  // Keep Unix socket paths short even on macOS.
  const root = fs.realpathSync(fs.mkdtempSync("/tmp/prune-tags-"));
  t.after(() => fs.rmSync(root, { recursive: true, force: true }));
  const file = (name) => path.join(root, name);
  const env = { ...process.env, HOME: file("home") };
  fs.mkdirSync(env.HOME);
  const run = (...args) =>
    execFileSync(path.join(__dirname, "reload.sh"), ["--prune", "--tmp-dir", root, ...args],
      { env, encoding: "utf8", timeout: 10000 });
  return { file, env, run };
}

test("preview and confirmation respect the newest companion and preserve shared paths", (t) => {
  const { file, run } = fixture(t);
  const logs = ["programa-debug-old.log", "programa-debug-old-bg.log", "programa-xcodebuild-old.log"];
  const sockets = ["programa-debug-old.sock", "programa-old.sock"];
  const dead = [...logs, ...sockets, "programa-old", "programa-staging-old"];
  for (const name of logs) fs.writeFileSync(file(name), "log");
  for (const name of sockets) {
    execFileSync("python3", ["-c", "import socket,sys; socket.socket(socket.AF_UNIX).bind(sys.argv[1])", file(name)]);
  }
  fs.mkdirSync(file("programa-old/Build/Products/Debug"), { recursive: true });
  fs.mkdirSync(file("programa-staging-old/Build/Products/Release"), { recursive: true });
  const recent = file("programa-debug-recent.log");
  fs.writeFileSync(recent, "log");
  fs.writeFileSync(file("programa-debug-recent-bg.log"), "fresh");
  const old = new Date(Date.now() - 48 * 3600000);
  for (const name of [...dead, "programa-debug-recent.log"]) fs.utimesSync(file(name), old, old);

  const preview = run();
  for (const name of dead) {
    assert.ok(preview.includes(name), preview);
    assert.ok(fs.existsSync(file(name)), name);
  }
  run("--yes");
  for (const name of dead) assert.ok(!fs.existsSync(file(name)), name);
  assert.ok(fs.existsSync(recent));

  const shared = file("home/Library/Developer/Xcode/DerivedData/programa-shared");
  fs.mkdirSync(shared, { recursive: true });
  fs.symlinkSync(shared, file("programa-recent"));
  fs.symlinkSync(shared, file("programa-cli"));
  fs.writeFileSync(file("programa-last-cli-path"), shared);
  fs.mkdirSync(file("programa-unrelated"));
  run("--yes", "--older-than-hours", "0");
  assert.ok(!fs.existsSync(recent));
  assert.ok(!fs.existsSync(file("programa-recent")));
  assert.equal(fs.realpathSync(file("programa-cli")), shared);
  assert.equal(fs.readFileSync(file("programa-last-cli-path"), "utf8"), shared);
  assert.ok(fs.existsSync(file("programa-unrelated")));
});

test("reserved names and a selected CLI inside temporary DerivedData survive pruning", (t) => {
  const { file, run } = fixture(t);
  const cli = file("programa-selected/Build/Products/Debug/programa");
  fs.mkdirSync(path.dirname(cli), { recursive: true });
  fs.writeFileSync(cli, "cli");
  fs.symlinkSync(cli, file("programa-cli"));
  fs.writeFileSync(file("programa-debug-bg.log"), "untagged");
  for (const name of ["debug", "staging", "501"]) {
    execFileSync("python3", ["-c", "import socket,sys; socket.socket(socket.AF_UNIX).bind(sys.argv[1])", file(`programa-${name}.sock`)]);
  }
  run("--yes", "--older-than-hours", "0");
  assert.equal(fs.readFileSync(file("programa-cli"), "utf8"), "cli");
  assert.equal(fs.readFileSync(file("programa-debug-bg.log"), "utf8"), "untagged");
  for (const name of ["debug", "staging", "501"]) assert.ok(fs.statSync(file(`programa-${name}.sock`)).isSocket());
});

test("listening sockets and running apps protect their entire tag while dead tags are removed", async (t) => {
  const { file, run } = fixture(t);
  const socket = file("programa-debug-online.sock");
  const server = net.createServer((client) => client.destroy());
  server.listen(socket);
  await once(server, "listening");
  t.after(() => server.close());
  const exe = file("Programa DEV Running Tag.app/Contents/MacOS/Programa DEV");
  fs.mkdirSync(path.dirname(exe), { recursive: true });
  fs.symlinkSync("/bin/sleep", exe);
  const app = spawn(exe, ["60"]);
  await once(app, "spawn");
  t.after(() => app.kill());
  const protectedLogs = ["programa-debug-online-bg.log", "programa-xcodebuild-running-tag.log"];
  for (const name of [...protectedLogs, "programa-debug-dead.log"]) fs.writeFileSync(file(name), "keep");
  run("--yes", "--older-than-hours", "0");
  assert.ok(app.kill(0), "fixture app must still be running");
  assert.ok(!fs.existsSync(file("programa-debug-dead.log")));
  assert.ok(fs.statSync(socket).isSocket());
  for (const name of protectedLogs) assert.equal(fs.readFileSync(file(name), "utf8"), "keep");
});

test("a shared build lock defers removal until released", (t) => {
  const { file, env, run } = fixture(t);
  const lock = file("home/Library/Developer/Xcode/DerivedData/.programa-tagged-builds.lock");
  fs.mkdirSync(path.dirname(lock), { recursive: true });
  const log = file("programa-xcodebuild-busy.log");
  fs.writeFileSync(log, "building");
  execFileSync("python3", ["-c", `
import fcntl, subprocess, sys
with open(sys.argv[1], "w") as lock:
    fcntl.flock(lock, fcntl.LOCK_SH)
    subprocess.run(sys.argv[2:], check=True)
`, lock, path.join(__dirname, "prune-tags.sh"), "--tmp-dir", file("."), "--yes", "--older-than-hours", "0"],
  { env, timeout: 10000 });
  assert.equal(fs.readFileSync(log, "utf8"), "building");
  run("--yes", "--older-than-hours", "0");
  assert.ok(!fs.existsSync(log));
});
