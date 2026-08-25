import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { link, mkdtemp, mkdir, readFile, rm, writeFile } from "node:fs/promises";
import { createServer } from "node:net";
import os from "node:os";
import path from "node:path";
import test from "node:test";

import {
  createExactSupervisorRun,
  disposeWindowsSupervisor,
  prepareWindowsSupervisor,
  validateWindowsJobLimits,
  verifySupervisorQuiescence,
} from "../src/windows-supervisor.js";
import type { WindowsSupervisorRuntime } from "../src/windows-supervisor.js";

test("atomically contains and kills a detached grandchild before issuing a one-use attestation", {
  skip: process.platform !== "win32" ? "Windows Job Object integration" : false,
  timeout: 30_000,
}, async () => {
  const root = await mkdtemp(path.join(os.tmpdir(), "symphony-job-object-test-"));
  const stateRoot = path.join(root, "state");
  const dummyRunner = path.join(root, "dummy-runner.cjs");
  const descendantPidFile = path.join(root, "descendant.pid");
  const resourceRunner = path.join(root, "resource-runner.cjs");
  await mkdir(stateRoot);
  await writeFile(dummyRunner, `
const { spawn } = require("node:child_process");
const fs = require("node:fs");
const child = spawn(process.execPath, ["-e", "setInterval(() => undefined, 1000)"], {
  detached: true,
  stdio: "ignore",
  windowsHide: true,
});
fs.writeFileSync(process.argv[2], String(child.pid));
child.unref();
setTimeout(() => process.exit(0), 100);
`, "utf8");
  await writeFile(resourceRunner, `
const { spawn } = require("node:child_process");
const fs = require("node:fs");
const mode = process.argv[2];
const output = process.argv[3];
if (mode === "timeout") {
  const child = spawn(process.execPath, ["-e", "setInterval(() => undefined, 1000)"], { detached: true, stdio: "ignore", windowsHide: true });
  child.once("spawn", () => { fs.writeFileSync(output, String(child.pid)); child.unref(); });
  setInterval(() => undefined, 1000);
} else if (mode === "process") {
  let failures = 0;
  let settled = 0;
  for (let index = 0; index < 24; index += 1) {
    try {
      const child = spawn(process.execPath, ["-e", "setInterval(() => undefined, 1000)"], { detached: true, stdio: "ignore", windowsHide: true });
      child.once("error", () => { failures += 1; settled += 1; });
      child.once("spawn", () => { child.unref(); settled += 1; });
    } catch (error) {
      failures += 1;
      settled += 1;
    }
  }
  setTimeout(() => { fs.writeFileSync(output, JSON.stringify({ failures, settled })); process.exit(failures > 0 ? 42 : 0); }, 750);
} else if (mode === "memory") {
  const chunks = [];
  try {
    for (let index = 0; index < 32; index += 1) {
      const chunk = Buffer.allocUnsafe(16 * 1024 * 1024);
      for (let offset = 0; offset < chunk.length; offset += 4096) chunk[offset] = index;
      chunks.push(chunk);
    }
    fs.writeFileSync(output, "memory workload unexpectedly completed");
    process.exit(0);
  } catch (error) {
    process.exit(43);
  }
} else {
  process.exit(44);
}
`, "utf8");

  let installed: WindowsSupervisorRuntime | undefined;
  try {
    installed = await prepareWindowsSupervisor(stateRoot);
    const accountResult = await spawnAndCapture(
      installed.probePath,
      ["--account-groups"],
      testEnvironment(),
      root,
    );
    assert.equal(accountResult.stderr, "");
    const account = JSON.parse(accountResult.stdout) as Record<string, unknown>;
    assert.deepEqual(Object.keys(account).sort(), [
      "administratorsSidPresent",
      "dockerUsersGroup",
      "dockerUsersSidPresent",
      "groupCount",
    ]);
    assert.ok(Number.isSafeInteger(account.groupCount) && Number(account.groupCount) >= 1);
    assert.ok(["absent", "resolved"].includes(String(account.dockerUsersGroup)));
    assert.equal(typeof account.administratorsSidPresent, "boolean");
    assert.equal(typeof account.dockerUsersSidPresent, "boolean");
    assert.equal(
      accountResult.code,
      account.administratorsSidPresent === true ? 20 : account.dockerUsersSidPresent === true ? 21 : 0,
    );
    const runtime: WindowsSupervisorRuntime = {
      ...installed,
      executablePath: process.execPath,
      prefixArgument: dummyRunner,
    };
    const args = [descendantPidFile];
    const run = await createExactSupervisorRun(runtime, testEnvironment(), args);
    const result = await spawnAndCapture(runtime.supervisorPath, args, run.environment, root);
    assert.equal(result.code, 0, result.stderr);
    await verifySupervisorQuiescence(runtime, run);

    const descendantPid = Number((await readFile(descendantPidFile, "utf8")).trim());
    assert.ok(Number.isSafeInteger(descendantPid) && descendantPid > 0);
    await waitForProcessExit(descendantPid);
    await assert.rejects(
      () => verifySupervisorQuiescence(runtime, run),
      /attestation/u,
      "an attestation nonce must be one-use",
    );

    const mismatched = await createExactSupervisorRun(runtime, testEnvironment(), ["expected"]);
    const rejected = await spawnAndCapture(runtime.supervisorPath, ["different"], mismatched.environment, root);
    assert.equal(rejected.code, 125);
    await assert.rejects(() => verifySupervisorQuiescence(runtime, mismatched), /attestation/u);

    const timeoutPidFile = path.join(root, "timeout-descendant.pid");
    const timeoutRuntime: WindowsSupervisorRuntime = {
      ...runtime,
      prefixArgument: resourceRunner,
      jobLimits: validateWindowsJobLimits({
        activeProcessLimit: 8,
        cpuRatePercent: 25,
        jobMemoryBytes: 512 * 1_024 * 1_024,
        wallClockTimeoutMs: 1_000,
      }),
    };
    const timeoutArgs = ["timeout", timeoutPidFile];
    const timeoutRun = await createExactSupervisorRun(timeoutRuntime, testEnvironment(), timeoutArgs);
    const timeoutResult = await spawnAndCapture(timeoutRuntime.supervisorPath, timeoutArgs, timeoutRun.environment, root);
    assert.equal(timeoutResult.code, 124, timeoutResult.stderr);
    await verifySupervisorQuiescence(timeoutRuntime, timeoutRun);
    await waitForProcessExit(Number((await readFile(timeoutPidFile, "utf8")).trim()));

    const processResultFile = path.join(root, "process-limit.json");
    const processRuntime: WindowsSupervisorRuntime = {
      ...timeoutRuntime,
      jobLimits: validateWindowsJobLimits({
        activeProcessLimit: 8,
        cpuRatePercent: 50,
        jobMemoryBytes: 512 * 1_024 * 1_024,
        wallClockTimeoutMs: 5_000,
      }),
    };
    const processArgs = ["process", processResultFile];
    const processRun = await createExactSupervisorRun(processRuntime, testEnvironment(), processArgs);
    const processResult = await spawnAndCapture(processRuntime.supervisorPath, processArgs, processRun.environment, root);
    assert.equal(processResult.code, 42, processResult.stderr);
    const processReport = JSON.parse(await readFile(processResultFile, "utf8")) as { failures: number };
    assert.ok(processReport.failures > 0, "active-process Job limit must reject excess children");
    await verifySupervisorQuiescence(processRuntime, processRun);

    const memoryRuntime: WindowsSupervisorRuntime = {
      ...timeoutRuntime,
      jobLimits: validateWindowsJobLimits({
        activeProcessLimit: 64,
        cpuRatePercent: 25,
        jobMemoryBytes: 128 * 1_024 * 1_024,
        wallClockTimeoutMs: 5_000,
      }),
    };
    const memoryArgs = ["memory", path.join(root, "memory-unexpected.txt")];
    const memoryRun = await createExactSupervisorRun(memoryRuntime, testEnvironment(), memoryArgs);
    const memoryResult = await spawnAndCapture(memoryRuntime.supervisorPath, memoryArgs, memoryRun.environment, root);
    assert.notEqual(memoryResult.code, 0, "Job memory ceiling must stop an over-limit workload");
    await verifySupervisorQuiescence(memoryRuntime, memoryRun);

    const tampered = await createExactSupervisorRun(timeoutRuntime, testEnvironment(), ["timeout", timeoutPidFile]);
    tampered.environment.SYMPHONY_SUPERVISOR_CPU_RATE_PERCENT = "80";
    const tamperedResult = await spawnAndCapture(timeoutRuntime.supervisorPath, ["timeout", timeoutPidFile], tampered.environment, root);
    assert.equal(tamperedResult.code, 125);
    await assert.rejects(() => verifySupervisorQuiescence(timeoutRuntime, tampered), /attestation/u);

    const pipePath = `\\\\.\\pipe\\symphony-supervisor-test-${process.pid}-${Date.now()}`;
    const pipeServer = createServer((socket) => socket.destroy());
    await new Promise<void>((resolve, reject) => {
      pipeServer.once("error", reject);
      pipeServer.listen(pipePath, resolve);
    });
    try {
      for (const mode of ["read", "write", "duplex"]) {
        const probe = await spawnAndCapture(installed.probePath, ["--pipe", mode, pipePath], testEnvironment(), root);
        assert.equal(probe.code, 0, probe.stderr);
        assert.deepEqual(JSON.parse(probe.stdout), { denied: false, code: "OPEN_SUCCEEDED" });
      }
    } finally {
      await new Promise<void>((resolve) => pipeServer.close(() => resolve()));
    }

    const scanRoot = path.join(root, "hard-link-scan");
    const scanSource = path.join(scanRoot, "source.txt");
    const scanAlias = path.join(scanRoot, "alias.txt");
    await mkdir(scanRoot);
    await writeFile(scanSource, "hard-link scanner canary", "utf8");
    await link(scanSource, scanAlias);
    const hardLinkScan = await spawnAndCapture(
      installed.probePath,
      ["--scan-tree", scanRoot, "100", "8", "5000"],
      testEnvironment(),
      root,
    );
    assert.equal(hardLinkScan.code, 8);
    assert.match(hardLinkScan.stderr, /multiply linked regular file/u);
  } finally {
    if (installed) {
      await disposeWindowsSupervisor(installed).catch(() => undefined);
    }
    await rm(root, { recursive: true, force: true });
  }
});

async function spawnAndCapture(
  executable: string,
  args: string[],
  environment: Record<string, string>,
  cwd: string,
): Promise<{ code: number; stderr: string; stdout: string }> {
  return await new Promise((resolve, reject) => {
    const child = spawn(executable, args, {
      cwd,
      env: environment,
      stdio: ["ignore", "pipe", "pipe"],
      windowsHide: true,
    });
    let stdout = "";
    let stderr = "";
    child.stdout.on("data", (chunk) => { stdout += String(chunk); });
    child.stderr.on("data", (chunk) => { stderr += String(chunk); });
    child.once("error", reject);
    child.once("exit", (code, signal) => {
      if (signal) {
        reject(new Error(`Supervisor exited via ${signal}`));
      } else {
        resolve({ code: code ?? 1, stderr, stdout });
      }
    });
  });
}

function testEnvironment(): Record<string, string> {
  return Object.fromEntries(
    Object.entries(process.env).filter((entry): entry is [string, string] => entry[1] !== undefined),
  );
}

async function waitForProcessExit(pid: number): Promise<void> {
  const deadline = Date.now() + 3_000;
  while (Date.now() < deadline) {
    try {
      process.kill(pid, 0);
    } catch (error) {
      if ((error as NodeJS.ErrnoException).code === "ESRCH") {
        return;
      }
      throw error;
    }
    await new Promise((resolve) => setTimeout(resolve, 25));
  }
  assert.fail(`Detached Job Object descendant ${pid} survived cleanup`);
}
