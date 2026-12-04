"use strict";

const { createHash } = require("node:crypto");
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

function validatedShipitRun(run, id) {
  if (
    typeof id !== "string" || !decimal.test(id) ||
    String(run.id) !== id ||
    run.path !== SHIPIT_WORKFLOW ||
    run.event !== "workflow_dispatch" ||
    run.head_branch !== "main" ||
    run.head_repository?.full_name !== SHIPIT_REPOSITORY ||
    run.status !== "completed" ||
    run.conclusion !== "success"
  ) throw new Error("Shipit run is not the successful protected preview dispatch");
  return validateShipitIdentity({ runId: id, attempt: String(run.run_attempt) });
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

async function verifyHandoff(request, shipitRun, shipitRunId, directory, received) {
  const shipit = validatedShipitRun(shipitRun, shipitRunId);
  const rebuilt = await createHandoff(request, shipit, directory);
  if (!isDeepStrictEqual(received, rebuilt))
    throw new Error("Shipit handoff provenance or immutable payload digest differs");
}

module.exports = { validateRequest, validatedShipitRun, createHandoff, verifyHandoff };

if (require.main === module) {
  const [mode, requestPath, runID, attemptOrRunFile, directory, manifestPath] = process.argv.slice(2);
  const json = (path) => JSON.parse(readFileSync(path, "utf8"));
  (async () => {
    if (mode === "request" && !requestPath) {
      const {
        SOURCE_RUN_ID: sourceRunId, SOURCE_ATTEMPT: sourceAttempt, CI_RUN_ID: ciRunId, CI_ATTEMPT: ciAttempt,
        TARGET_SHA: sha, EFFECTIVE_VERSION: version, EFFECTIVE_BUILD: build,
      } = process.env;
      console.log(JSON.stringify(validateRequest({ sourceRunId, sourceAttempt, ciRunId, ciAttempt, sha, version, build })));
    } else if (mode === "seal" && directory && !manifestPath) {
      const result = await createHandoff(json(requestPath), { runId: runID, attempt: attemptOrRunFile }, directory);
      console.log(JSON.stringify(result));
    } else if (mode === "verify" && directory && manifestPath) {
      await verifyHandoff(json(requestPath), json(attemptOrRunFile), runID, directory, json(manifestPath));
      console.log("Verified the exact Shipit run and all four Mac payload digests");
    } else {
      throw new Error("Expected request, seal REQUEST RUN ATTEMPT PAYLOAD_DIR, or verify REQUEST RUN RUN_JSON PAYLOAD_DIR MANIFEST");
    }
  })().catch((error) => {
    console.error(error.message);
    process.exitCode = 1;
  });
}
