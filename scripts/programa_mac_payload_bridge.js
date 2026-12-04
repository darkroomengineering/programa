"use strict";

const { createHash } = require("node:crypto");
const { execFileSync } = require("node:child_process");
const { setTimeout: sleep } = require("node:timers/promises");
const { createReadStream, lstatSync, readFileSync, readdirSync } = require("node:fs");
const { join } = require("node:path");
const { isDeepStrictEqual } = require("node:util");
const { deriveReleaseBuildIdentity } = require("./release_build_identity");
const { createCandidateManifest, validateReleasePayloadReferences } = require("./rolling_release_state");

const SHIPIT_REPOSITORY = "darkroomengineering/shipit";
const SHIPIT_WORKFLOW = ".github/workflows/programa-mac-signed-preview.yml";
const repository = "darkroomengineering/programa";
const decimal = /^[1-9][0-9]*$/;

function validateRequest(request) {
  const { sourceRunId, sourceAttempt, ciRunId, ciAttempt, sha, version, build } = request;
  // GitHub can reuse release-identity outputs when only failed jobs are rerun.
  const buildAttempt = typeof build === "string" ? String(Number(build.slice(-3))) : "";
  if (
    Object.keys(request).length !== 7 ||
    typeof sourceAttempt !== "string" ||
    !decimal.test(sourceAttempt) ||
    BigInt(sourceAttempt) > 999n ||
    !decimal.test(buildAttempt) ||
    BigInt(buildAttempt) > BigInt(sourceAttempt) ||
    typeof sha !== "string" ||
    typeof version !== "string" ||
    !/^[a-f0-9]{40}$/.test(sha) ||
    !/^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$/.test(version) ||
    build !== deriveReleaseBuildIdentity({
      eventName: "workflow_run",
      workflowRunId: sourceRunId,
      workflowRunAttempt: buildAttempt,
      upstreamRunId: ciRunId,
      upstreamRunAttempt: ciAttempt,
    })
  ) throw new Error("Invalid Programa Mac payload request");
  return { sourceRunId, sourceAttempt, ciRunId, ciAttempt, sha, version, build };
}

function checkShipitRun(run, id, workflowId) {
  const validPath = [SHIPIT_WORKFLOW, `${SHIPIT_WORKFLOW}@main`, `${SHIPIT_WORKFLOW}@refs/heads/main`];
  if (
    typeof id !== "string" || !decimal.test(id) ||
    typeof workflowId !== "string" || !decimal.test(workflowId) ||
    String(run.id) !== id ||
    String(run.workflow_id) !== workflowId ||
    !validPath.includes(run.path) ||
    run.event !== "workflow_dispatch" ||
    run.head_branch !== "main" ||
    run.head_repository?.full_name !== SHIPIT_REPOSITORY
  ) throw new Error("Shipit run is not the protected preview dispatch");
  return validateShipitIdentity({ runId: id, attempt: String(run.run_attempt) });
}

function validatedShipitRun(run, id, workflowId) {
  const identity = checkShipitRun(run, id, workflowId);
  if (run.status !== "completed" || run.conclusion !== "success")
    throw new Error(`Shipit preview did not succeed: ${run.conclusion || run.status}`);
  return identity;
}

async function waitForShipitRun(fetchRun, id, workflowId, {
  timeoutMs = 90 * 60_000,
  intervalMs = 15_000,
  maxConsecutiveErrors = 5,
  now = () => performance.now(),
  pause = sleep,
} = {}) {
  if (typeof id !== "string" || !decimal.test(id) || typeof workflowId !== "string" || !decimal.test(workflowId))
    throw new Error("Invalid Shipit run or workflow ID");
  const deadline = now() + timeoutMs;
  let failures = 0;
  const pending = new Set(["queued", "in_progress", "requested", "waiting", "pending"]);
  while (now() < deadline) {
    let run;
    try {
      run = await fetchRun(Math.min(15_000, Math.ceil(deadline - now())));
      failures = 0;
    } catch (error) {
      if (++failures >= maxConsecutiveErrors) throw new Error("Could not poll Shipit via Actions REST", { cause: error });
    }
    if (run !== undefined) {
      checkShipitRun(run, id, workflowId);
      if (run.status === "completed") {
        validatedShipitRun(run, id, workflowId);
        return run;
      }
      if (!pending.has(run.status)) throw new Error(`Unexpected Shipit workflow status: ${run.status}`);
    }
    const next = failures ? Math.min(intervalMs * 2 ** (failures - 1), 30_000) : intervalMs;
    const remaining = deadline - now();
    if (remaining > 0) await pause(Math.min(remaining, next));
  }
  throw new Error(`Timed out waiting for Shipit preview ${id}`);
}

function validateShipitIdentity({ runId, attempt }) {
  if (typeof runId !== "string" || !decimal.test(runId) ||
      typeof attempt !== "string" || !decimal.test(attempt) || BigInt(attempt) > 999n
  ) throw new Error("Invalid Shipit workflow run identity");
  return { runId, attempt };
}

async function asset(directory, name, role) {
  const title = join(directory, name);
  const stat = lstatSync(title);
  if (!stat.isFile()) throw new Error(`${name} is not a regular payload file`);
  const hash = createHash("sha256");
  for await (const bytes of createReadStream(title)) hash.update(bytes);
  return { name, role, size: stat.size, sha256: hash.digest("hex") };
}

async function createHandoff(request, shipit, directory) {
  request = validateRequest(request);
  shipit = validateShipitIdentity(shipit);
  const files = [
    [`programa-macos-${request.build}.dmg`, "immutable"],
    [`programa-dSYMs-${request.build}.zip`, "immutable"],
    ["appcast.xml", "appcast"],
    ["programa-macos.dmg", "stable-alias"],
  ];
  if (!lstatSync(directory).isDirectory()) throw new Error("The payload path is not a directory");
  const names = readdirSync(directory).sort();
  if (JSON.stringify(names) !== JSON.stringify(files.map(([name]) => name).sort()))
    throw new Error("The staged Mac payload must contain exactly its four release files");
  const manifest = createCandidateManifest({
    targetSha: request.sha,
    version: request.version,
    build: request.build,
    assets: await Promise.all(files.map(([name, role]) => asset(directory, name, role))),
  });
  const appcastXml = readFileSync(join(directory, "appcast.xml"), "utf8");
  if (!appcastXml.includes("<!-- sparkle-signatures:"))
    throw new Error("A Programa preview requires a signed Sparkle feed");
  validateReleasePayloadReferences({ appcastXml, manifest, repository, tag: "rolling" });
  const versions = [...appcastXml.matchAll(/<sparkle:shortVersionString>([0-9]+\.[0-9]+\.[0-9]+)<\/sparkle:shortVersionString>/g)];
  if (versions.length !== 1 || versions[0][1] !== request.version)
    throw new Error("The signed appcast marketing version does not match the request");
  return { schemaVersion: 1, request, shipit, manifest };
}

async function verifyHandoff(request, shipitRun, shipitRunId, workflowId, directory, received) {
  const shipit = validatedShipitRun(shipitRun, shipitRunId, workflowId);
  const rebuilt = await createHandoff(request, shipit, directory);
  if (!isDeepStrictEqual(received, rebuilt))
    throw new Error("Shipit handoff provenance or immutable payload digest differs");
}

module.exports = { validateRequest, validatedShipitRun, waitForShipitRun, createHandoff, verifyHandoff };

if (require.main === module) {
  const [mode, ...args] = process.argv.slice(2);
  const json = (path) => JSON.parse(readFileSync(path, "utf8"));
  (async () => {
    if (mode === "request" && args.length === 0) {
      const {
        SOURCE_RUN_ID: sourceRunId, SOURCE_ATTEMPT: sourceAttempt, CI_RUN_ID: ciRunId, CI_ATTEMPT: ciAttempt,
        TARGET_SHA: sha, EFFECTIVE_VERSION: version, EFFECTIVE_BUILD: build,
      } = process.env;
      console.log(JSON.stringify(validateRequest({ sourceRunId, sourceAttempt, ciRunId, ciAttempt, sha, version, build })));
    } else if (mode === "seal" && args.length === 4) {
      const [requestPath, runID, attempt, directory] = args;
      const result = await createHandoff(json(requestPath), { runId: runID, attempt }, directory);
      console.log(JSON.stringify(result));
    } else if (mode === "wait" && args.length === 2) {
      const [runID, workflowId] = args;
      const run = await waitForShipitRun(
        (timeout) => JSON.parse(execFileSync("gh", ["api", `repos/${SHIPIT_REPOSITORY}/actions/runs/${runID}`], {
          encoding: "utf8", timeout, stdio: ["ignore", "pipe", "ignore"],
        })),
        runID, workflowId,
      );
      console.log(JSON.stringify(run));
    } else if (mode === "verify" && args.length === 6) {
      const [requestPath, runID, workflowId, runFile, directory, manifestPath] = args;
      await verifyHandoff(json(requestPath), json(runFile), runID, workflowId, directory, json(manifestPath));
      console.log("Verified the exact Shipit run and all four Mac payload digests");
    } else {
      throw new Error("Expected request, wait RUN WORKFLOW, seal REQUEST RUN ATTEMPT PAYLOAD_DIR, or verify REQUEST RUN WORKFLOW RUN_JSON PAYLOAD_DIR MANIFEST");
    }
  })().catch((error) => {
    console.error(error.message);
    process.exitCode = 1;
  });
}
