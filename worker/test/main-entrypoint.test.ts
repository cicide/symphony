import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import path from "node:path";
import test from "node:test";

test("compiled entrypoint invokes main on this platform", () => {
  const result = spawnSync(process.execPath, [path.resolve("dist/src/main.js")], {
    encoding: "utf8",
    env: {},
    windowsHide: true,
  });

  assert.equal(result.status, 1);
  assert.match(result.stderr, /SYMPHONY_COORDINATOR_URL is required/);
});
