"use strict";

const test = require("node:test");
const assert = require("node:assert/strict");
const { spawnSync } = require("node:child_process");
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");

const observer = path.resolve(__dirname, "../.github/actions/attest-release/observe.cjs");
const failure = "::error ::InternalError: error creating tlog entry - (500) unexpected result from transparency log\n";

for (const [name, message, expected] of [
  ["tlog 500", failure, "retry=true\n"],
  ["Windows tlog 503", failure.replace("500", "503").replace(" ::", "::").replace("\n", "\r\n"), "retry=true\n"],
  ["tlog permission failure", failure.replace("500", "403"), ""],
  ["unrelated 500", "::error::InternalError: error uploading attestation - (500)\n", ""],
  ["tlog error quoted in a log", `debug: ${failure}`, ""],
]) {
  test(`attestation preserves failure and signals retry only for tlog 5xx: ${name}`, (t) => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), "attest-"));
    t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
    const output = path.join(dir, "output");
    fs.writeFileSync(output, "");
    const result = spawnSync(process.execPath, [
      "--require", observer, "-e", "process.stdout.write(process.argv[1]); process.exitCode = 1", message,
    ], { encoding: "utf8", env: { ...process.env, GITHUB_OUTPUT: output } });
    assert.equal(result.status, 1);
    assert.equal(result.stdout, message, result.stderr);
    assert.equal(fs.readFileSync(output, "utf8"), expected);
  });
}
