"use strict";

const assert = require("node:assert/strict");
const { mkdtempSync, rmSync, writeFileSync } = require("node:fs");
const { tmpdir } = require("node:os");
const { join } = require("node:path");
const test = require("node:test");
const { createHandoff, validateRequest, verifyHandoff, waitForShipitRun } = require("./programa_mac_payload_bridge");

const request = {
  sourceRunId: "47351804425",
  sourceAttempt: "2",
  ciRunId: "47351804000",
  ciAttempt: "1",
  sha: "a".repeat(40),
  version: "0.7.693",
  build: "47351804000001002",
};

const runId = "47351804428";
const workflowId = "99";
const run = {
  id: Number(runId),
  workflow_id: Number(workflowId),
  run_attempt: 1,
  path: ".github/workflows/programa-mac-signed-preview.yml",
  event: "workflow_dispatch",
  head_branch: "main",
  head_repository: { full_name: "darkroomengineering/shipit" },
  status: "completed",
  conclusion: "success",
};

function fixture(t) {
  const directory = mkdtempSync(join(tmpdir(), "programa-mac-bridge-"));
  t.after(() => rmSync(directory, { recursive: true, force: true }));
  const immutable = `programa-macos-${request.build}.dmg`;
  writeFileSync(join(directory, immutable), "image one");
  writeFileSync(join(directory, "programa-macos.dmg"), "image one");
  writeFileSync(join(directory, `programa-dSYMs-${request.build}.zip`), "symbols");
  writeFileSync(join(directory, "appcast.xml"), `
    <!-- sparkle-signatures: fixture -->
    <rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
      <channel><item>
        <sparkle:version>${request.build}</sparkle:version>
        <sparkle:shortVersionString>${request.version}</sparkle:shortVersionString>
        <enclosure url="https://github.com/darkroomengineering/programa/releases/download/rolling/${immutable}"
          length="9" sparkle:edSignature="${Buffer.alloc(64, 1).toString("base64")}" />
      </item></channel>
    </rss>
  `);
  return { directory, immutable };
}

test("checks the exact rolling build from the upstream CI and release attempts", () => {
  assert.deepEqual(validateRequest(request), request);
  assert.throws(() => validateRequest({ ...request, sourceAttempt: "1" }), /Invalid Programa Mac payload request/);
  assert.doesNotThrow(() => validateRequest({ ...request, sourceAttempt: "3" }));
  assert.throws(() => validateRequest({ ...request, ciRunId: "47351804001" }), /Invalid Programa Mac payload request/);
});

test("emits and checks a four-file handoff from the exact Shipit run and attempt", async (t) => {
  const { directory } = fixture(t);
  const manifest = await createHandoff(request, { runId, attempt: "1" }, directory);
  await verifyHandoff(request, run, runId, workflowId, directory, JSON.parse(JSON.stringify(manifest)));
  await assert.rejects(verifyHandoff({ ...request, sha: "b".repeat(40) }, run, runId, workflowId, directory, manifest), /provenance/);
  await assert.rejects(verifyHandoff(request, { ...run, run_attempt: 2 }, runId, workflowId, directory, manifest), /provenance/);
  await assert.rejects(verifyHandoff(request, { ...run, head_branch: "test" }, runId, workflowId, directory, manifest), /protected preview dispatch/);
});

test("rejects a replaced immutable DMG even if its size and the stable alias still match", async (t) => {
  const { directory, immutable } = fixture(t);
  const manifest = await createHandoff(request, { runId, attempt: "1" }, directory);
  writeFileSync(join(directory, immutable), "image two");
  writeFileSync(join(directory, "programa-macos.dmg"), "image two");
  await assert.rejects(verifyHandoff(request, run, runId, workflowId, directory, manifest), /immutable payload digest differs/);
});

test("does not accept a Windows file in the Mac payload", async (t) => {
  const { directory } = fixture(t);
  writeFileSync(join(directory, "programa-windows.exe"), "an untouched product");
  await assert.rejects(createHandoff(request, { runId, attempt: "1" }, directory), /exactly its four release files/);
});

test("accepts only the exact workflow ID with the bare or main-qualified workflow path", async (t) => {
  const { directory } = fixture(t);
  const handoff = await createHandoff(request, { runId, attempt: "1" }, directory);
  for (const qualifier of ["", "@main", "@refs/heads/main"]) {
    await verifyHandoff(request, { ...run, path: run.path + qualifier }, runId, workflowId, directory, handoff);
  }
  for (const changed of [
    { path: run.path + "@refs/heads/staging" },
    { path: run.path + "@refs/tags/main" },
    { path: ".github/workflows/other.yml@main" },
    { workflow_id: Number(workflowId) + 1 },
  ]) {
    await assert.rejects(
      verifyHandoff(request, { ...run, ...changed }, runId, workflowId, directory, handoff),
      /protected preview dispatch/,
    );
  }
});

test("polls through a transient REST error and a pending state to the original successful run", async () => {
  let calls = 0;
  let elapsed = 0;
  const result = await waitForShipitRun(async () => {
    calls++;
    if (calls === 1) throw new Error("REST endpoint not ready");
    return calls === 2 ? { ...run, status: "waiting", conclusion: null } : run;
  }, runId, workflowId, {
    timeoutMs: 100,
    intervalMs: 5,
    now: () => elapsed,
    pause: async (milliseconds) => { elapsed += milliseconds; },
  });
  assert.equal(result, run);
  assert.equal(calls, 3);
  assert.equal(elapsed, 10);
});

test("fails polling on a non-successful conclusion or when its deadline runs out", async () => {
  await assert.rejects(
    waitForShipitRun(async () => ({ ...run, conclusion: "cancelled" }), runId, workflowId),
    /did not succeed: cancelled/,
  );
  let elapsed = 0;
  await assert.rejects(
    waitForShipitRun(async () => ({ ...run, status: "queued", conclusion: null }), runId, workflowId, {
      timeoutMs: 15,
      intervalMs: 5,
      now: () => elapsed,
      pause: async (milliseconds) => { elapsed += milliseconds; },
    }),
    /Timed out/,
  );
  assert.equal(elapsed, 15);
});

test("stops after the consecutive Actions REST error limit", async () => {
  let calls = 0;
  await assert.rejects(
    waitForShipitRun(async () => {
      calls++;
      throw new Error("REST temporarily unavailable");
    }, runId, workflowId, { maxConsecutiveErrors: 3, pause: async () => {} }),
    /Could not poll Shipit via Actions REST/,
  );
  assert.equal(calls, 3);
});
