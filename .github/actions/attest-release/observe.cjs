"use strict";

const { appendFileSync } = require("node:fs");

// The pinned @actions/core emits each annotation in one write. Preserve the
// command and exit status. Unknown error formats must never authorize a retry.
const tlogFailure = /^::error ?::InternalError: error creating tlog entry - \(5[0-9]{2}\) unexpected result from transparency log\r?\n$/;
const write = process.stdout.write;
process.stdout.write = function (chunk, ...args) {
  if (process.env.GITHUB_OUTPUT && typeof chunk === "string" && tlogFailure.test(chunk)) {
    appendFileSync(process.env.GITHUB_OUTPUT, "retry=true\n");
  }
  return write.call(this, chunk, ...args);
};
