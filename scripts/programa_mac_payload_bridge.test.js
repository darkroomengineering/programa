"use strict";

const assert = require("node:assert/strict");
const { mkdtempSync, rmSync, writeFileSync } = require("node:fs");
const { tmpdir } = require("node:os");
const { join } = require("node:path");
const test = require("node:test");
const { createHandoff, validateRequest, verifyHandoff } = require("./programa_mac_payload_bridge");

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
const run = {
  id: Number(runId),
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
  await verifyHandoff(request, run, runId, directory, JSON.parse(JSON.stringify(manifest)));
  await assert.rejects(verifyHandoff({ ...request, sha: "b".repeat(40) }, run, runId, directory, manifest), /provenance/);
  await assert.rejects(verifyHandoff(request, { ...run, run_attempt: 2 }, runId, directory, manifest), /provenance/);
  await assert.rejects(verifyHandoff(request, { ...run, head_branch: "test" }, runId, directory, manifest), /protected preview dispatch/);
});

test("rejects a replaced immutable DMG even if its size and the stable alias still match", async (t) => {
  const { directory, immutable } = fixture(t);
  const manifest = await createHandoff(request, { runId, attempt: "1" }, directory);
  writeFileSync(join(directory, immutable), "image two");
  writeFileSync(join(directory, "programa-macos.dmg"), "image two");
  await assert.rejects(verifyHandoff(request, run, runId, directory, manifest), /immutable payload digest differs/);
});

test("does not accept a Windows file in the Mac payload", async (t) => {
  const { directory } = fixture(t);
  writeFileSync(join(directory, "programa-windows.exe"), "an untouched product");
  await assert.rejects(createHandoff(request, { runId, attempt: "1" }, directory), /exactly its four release files/);
});
