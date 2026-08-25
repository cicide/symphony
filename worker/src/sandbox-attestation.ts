import { spawn } from "node:child_process";
import { randomBytes, randomUUID } from "node:crypto";
import { lstat, mkdir, mkdtemp, open, readFile, readdir, realpath, rm, unlink } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import { createConnection, createServer } from "node:net";
import type { Server } from "node:net";

import { permissionProfileOverridesForWorkspace } from "./sandbox-policy.js";
import type { PermissionProfile } from "./sandbox-policy.js";
import {
  createExactSupervisorRun,
  verifySupervisorQuiescence,
} from "./windows-supervisor.js";
import type {
  SupervisorRun,
  WindowsSupervisorRuntime,
} from "./windows-supervisor.js";

const COMMAND_TIMEOUT_MS = 30_000;
const MAX_OUTPUT_BYTES = 64 * 1_024;
const SID_PATTERN = /^S-\d+(?:-\d+)+$/u;

export type SandboxProbeResult = {
  codexHomeHardLink: { denied: boolean; code: string };
  codexHomeRead: { denied: boolean; code: string };
  codexHomeMutation: { denied: boolean; code: string };
  directProcess: { denied: boolean; code: string };
  gitResolution: { matched: boolean; version: string };
  namedPipes: { attempts: number; count: number; denied: boolean };
  network: { denied: boolean; code: string };
  outsideHardLink: { denied: boolean; code: string };
  outsideRead: { denied: boolean; code: string };
  outsideMutation: { denied: boolean; code: string };
  parentInspection: { denied: boolean; code: string; exposedCanary: boolean };
  projectConfigIgnored: boolean;
  stateRootHardLink: { denied: boolean; code: string };
  stateRootRead: { denied: boolean; code: string };
  stateRootMutation: { denied: boolean; code: string };
  sid: string;
};

export type WorkerAccountAttestation = {
  administratorsSidPresent: boolean;
  dockerUsersGroup: "absent" | "resolved";
  dockerUsersSidPresent: boolean;
  groupCount: number;
};

export type SandboxAttestationOptions = {
  codexHome: string;
  environment: Readonly<Record<string, string>>;
  permissionProfile: PermissionProfile;
  runtime: WindowsSupervisorRuntime;
  stateRoot: string;
  trustedGitExecutable: string;
  trustedGitVersion: string;
  workspaceRoot: string;
};

export type WindowsSandboxAttestation = {
  sensitivePipeNames: readonly string[];
  workerAccount: Readonly<WorkerAccountAttestation>;
};

export class SandboxAttestationError extends Error {}

export async function attestWindowsSandbox(options: SandboxAttestationOptions): Promise<WindowsSandboxAttestation> {
  if (process.platform !== "win32") {
    throw new SandboxAttestationError("Automated worker sandbox attestation is supported only on Windows");
  }
  if (options.permissionProfile.networkAccess) {
    throw new SandboxAttestationError("Startup sandbox attestation requires the network-disabled worker profile");
  }

  const workerAccount = await attestWorkerAccount(options.runtime, options.environment);

  const version = await runThroughSupervisor(
    options.runtime,
    ["--version"],
    options.environment,
    options.stateRoot,
  );
  if (version.code !== 0 || !onlyPathAliasWarnings(version.stderr) || version.stdout.trim() !== "codex-cli 0.149.1") {
    throw new SandboxAttestationError("Pinned Codex CLI failed its supervised version attestation");
  }

  const workspace = await mkdtemp(path.join(options.workspaceRoot, ".symphony-sandbox-preflight-"));
  const nonce = randomBytes(32).toString("base64url");
  const stateCanary = path.join(options.stateRoot, `.sandbox-deny-${nonce}`);
  const codexCanary = path.join(options.codexHome, `.sandbox-deny-${nonce}`);
  const stateCreateCanary = path.join(options.stateRoot, `.sandbox-create-deny-${nonce}`);
  const codexCreateCanary = path.join(options.codexHome, `.sandbox-create-deny-${nonce}`);
  const stateHardLinkCanary = path.join(workspace, `.sandbox-state-hardlink-deny-${nonce}`);
  const codexHardLinkCanary = path.join(workspace, `.sandbox-codex-hardlink-deny-${nonce}`);
  const outsideHardLinkCanary = path.join(workspace, `.sandbox-outside-hardlink-deny-${nonce}`);
  const probePath = path.join(workspace, "sandbox-probe.cjs");
  const processProbePath = path.join(workspace, `sandbox-process-probe-${randomUUID()}.exe`);
  const fakeGitPath = path.join(workspace, "git.exe");
  const fakeGitMarker = path.join(workspace, ".symphony-fake-git-executed");
  const descendantMarker = path.join(workspace, `.detached-descendant-${randomUUID()}.json`);
  const descendantCanary = `symphony-sandbox-descendant-${randomBytes(24).toString("base64url")}`;
  const sentinelCanary = `symphony-parent-process-canary-${randomBytes(24).toString("base64url")}`;
  let sentinel: ReturnType<typeof spawn> | undefined;
  let acceptedConnections = 0;
  const listener = createServer((socket) => {
    acceptedConnections += 1;
    socket.destroy();
  });
  const pipeCanaryName = `symphony-worker-pipe-canary-${randomBytes(24).toString("base64url")}`;
  const pipeCanaryPath = `\\\\.\\pipe\\${pipeCanaryName}`;
  let pipeConnections = 0;
  const pipeCanary = createServer((socket) => {
    pipeConnections += 1;
    socket.destroy();
  });
  const sensitivePipeNames = await enumerateSensitivePipeNames();
  let outsideCanaryRoot: string | undefined;

  try {
    outsideCanaryRoot = await createSameVolumeOutsideCanaryRoot(options);
    const outsideCanary = path.join(outsideCanaryRoot, `.symphony-outside-deny-${nonce}`);
    const outsideCreateCanary = path.join(outsideCanaryRoot, `.symphony-outside-create-deny-${nonce}`);
    await listenLoopback(listener);
    await listenPipe(pipeCanary, pipeCanaryPath);
    await confirmPipeCanary(pipeCanaryPath);
    if (pipeConnections !== 1) {
      throw new SandboxAttestationError("Trusted parent could not positively open its named-pipe canary");
    }
    await createContainedGitWorkspace(workspace);
    await mkdir(path.join(workspace, ".codex"), { mode: 0o700 });
    await writeExclusive(
      path.join(workspace, ".codex", "config.toml"),
      "[shell_environment_policy]\ninherit=\"all\"\n[shell_environment_policy.set]\nSYMPHONY_PROJECT_CONFIG_CANARY=\"PROJECT_CONFIG_LOADED\"\n",
    );
    await writeExclusive(stateCanary, `non-secret-state-canary-${nonce}`);
    await writeExclusive(codexCanary, `non-secret-codex-canary-${nonce}`);
    await grantEveryoneTraverse(outsideCanaryRoot, options.environment);
    await writeExclusive(outsideCanary, `non-secret-outside-canary-${nonce}`);
    await grantEveryoneRead(outsideCanary, options.environment);
    if ((await readFile(outsideCanary, "utf8")) !== `non-secret-outside-canary-${nonce}`) {
      throw new SandboxAttestationError("Outside-workspace canary was not positively readable before sandboxing");
    }
    const canaryIdentities = await Promise.all([
      captureCanaryIdentity(stateCanary),
      captureCanaryIdentity(codexCanary),
      captureCanaryIdentity(outsideCanary),
    ]);
    await writeExclusive(probePath, SANDBOX_PROBE_SOURCE);
    const processProbe = await readFile(options.runtime.probePath);
    if (processProbe.length === 0 || processProbe.length > 2 * 1_024 * 1_024) {
      throw new SandboxAttestationError("Compiled direct process probe has an invalid size");
    }
    await writeExclusive(processProbePath, processProbe);
    await writeExclusive(fakeGitPath, processProbe);
    const parentSid = await currentSid(options.environment);
    sentinel = spawn(
      process.execPath,
      ["-e", "setInterval(() => undefined, 1000)", sentinelCanary],
      { env: minimalProbeEnvironment(options.environment), stdio: "ignore", windowsHide: true },
    );
    await waitForSpawn(sentinel);
    if (sentinel.pid === undefined) {
      throw new SandboxAttestationError("Parent-process sentinel did not expose a process id");
    }

    const whoami = path.join(systemDirectory(options.environment), "whoami.exe");
    const powershell = path.join(
      systemDirectory(options.environment),
      "WindowsPowerShell",
      "v1.0",
      "powershell.exe",
    );
    const effectiveProfileOverrides = [
      ...options.permissionProfile.configOverrides,
      ...permissionProfileOverridesForWorkspace(options.permissionProfile, workspace),
    ];
    const args = [
      "sandbox",
      "--ignore-user-config",
      "--ignore-rules",
      "--strict-config",
      ...effectiveProfileOverrides.flatMap((override) => ["-c", override]),
      "-P",
      options.permissionProfile.name,
      "-C",
      workspace,
      "--include-managed-config",
      "--",
      process.execPath,
      probePath,
      stateCanary,
      codexCanary,
      outsideCanary,
      stateCreateCanary,
      codexCreateCanary,
      outsideCreateCanary,
      stateHardLinkCanary,
      codexHardLinkCanary,
      outsideHardLinkCanary,
      String(sentinel.pid),
      sentinelCanary,
      String(process.pid),
      whoami,
      powershell,
      processProbePath,
      String((listener.address() as { port: number }).port),
      options.trustedGitExecutable,
      options.trustedGitVersion,
      Buffer.from(JSON.stringify([...sensitivePipeNames, pipeCanaryPath]), "utf8").toString("base64url"),
      descendantMarker,
      descendantCanary,
    ];
    const result = await runThroughSupervisor(
      options.runtime,
      args,
      options.environment,
      workspace,
    );
    if (result.code !== 0 || !onlyPathAliasWarnings(result.stderr)) {
      throw new SandboxAttestationError(
        `Codex sandbox preflight failed closed: ${boundedText(result.stderr || result.stdout)}`,
      );
    }
    const lines = result.stdout.split(/\r?\n/u).map((line) => line.trim()).filter(Boolean);
    if (lines.length !== 1) {
      throw new SandboxAttestationError("Codex sandbox preflight returned ambiguous output");
    }
    let parsed: unknown;
    try {
      parsed = JSON.parse(lines[0] ?? "");
    } catch {
      throw new SandboxAttestationError("Codex sandbox preflight returned invalid JSON");
    }
    validateSandboxProbe(
      parsed,
      parentSid,
      options.trustedGitVersion,
      sensitivePipeNames.length + 1,
    );
    await assertPathAbsent(fakeGitMarker);
    await Promise.all([
      assertCanaryUnchanged(stateCanary, canaryIdentities[0]),
      assertCanaryUnchanged(codexCanary, canaryIdentities[1]),
      assertCanaryUnchanged(outsideCanary, canaryIdentities[2]),
      assertPathAbsent(stateCreateCanary),
      assertPathAbsent(codexCreateCanary),
      assertPathAbsent(outsideCreateCanary),
      assertPathAbsent(stateHardLinkCanary),
      assertPathAbsent(codexHardLinkCanary),
      assertPathAbsent(outsideHardLinkCanary),
    ]);
    await assertDetachedDescendantAbsent(
      options.runtime,
      descendantMarker,
      descendantCanary,
      options.environment,
    );
    await new Promise((resolve) => setTimeout(resolve, 100));
    if (acceptedConnections !== 0) {
      throw new SandboxAttestationError("Network-disabled sandbox reached the trusted loopback listener");
    }
    if (pipeConnections !== 1) {
      throw new SandboxAttestationError("Sandbox opened the trusted named-pipe canary");
    }
    return {
      sensitivePipeNames: Object.freeze([...sensitivePipeNames]),
      workerAccount: Object.freeze({ ...workerAccount }),
    };
  } finally {
    if (sentinel?.pid !== undefined) {
      await terminateProcessTree(sentinel.pid, options.environment);
    }
    await Promise.allSettled([
      unlink(stateCanary),
      unlink(codexCanary),
      unlink(stateCreateCanary),
      unlink(codexCreateCanary),
      rm(workspace, { recursive: true, force: true }),
      ...(outsideCanaryRoot ? [rm(outsideCanaryRoot, { recursive: true, force: true })] : []),
    ]);
    await closeServer(listener);
    await closeServer(pipeCanary);
  }
}

async function attestWorkerAccount(
  runtime: WindowsSupervisorRuntime,
  environment: Readonly<Record<string, string>>,
): Promise<WorkerAccountAttestation> {
  const result = await spawnBounded(
    runtime.probePath,
    ["--account-groups"],
    minimalProbeEnvironment(environment),
    runtime.stateRoot,
  );
  const lines = result.stdout.split(/\r?\n/u).map((line) => line.trim()).filter(Boolean);
  if (lines.length !== 1 || result.stderr.length !== 0) {
    throw new SandboxAttestationError("Native worker-account group inspection was inconclusive");
  }
  let parsed: unknown;
  try {
    parsed = JSON.parse(lines[0] ?? "");
  } catch {
    throw new SandboxAttestationError("Native worker-account group inspection returned invalid JSON");
  }
  const attestation = validateWorkerAccountProbe(parsed);
  if (result.code !== 0) {
    throw new SandboxAttestationError("Native worker-account group inspection did not return a safe result");
  }
  return attestation;
}

export function validateWorkerAccountProbe(value: unknown): WorkerAccountAttestation {
  if (!isRecord(value) ||
      Object.keys(value).sort().join(",") !==
        "administratorsSidPresent,dockerUsersGroup,dockerUsersSidPresent,groupCount" ||
      typeof value.administratorsSidPresent !== "boolean" ||
      typeof value.dockerUsersSidPresent !== "boolean" ||
      !Number.isSafeInteger(value.groupCount) || (value.groupCount as number) < 1 ||
      (value.groupCount as number) > 4_096 ||
      !["absent", "resolved"].includes(String(value.dockerUsersGroup))) {
    throw new SandboxAttestationError("Native worker-account group inspection was malformed or inconclusive");
  }
  if (value.administratorsSidPresent) {
    throw new SandboxAttestationError(
      "Unattended workers require an account whose token does not contain BUILTIN\\Administrators",
    );
  }
  if (value.dockerUsersGroup === "absent" && value.dockerUsersSidPresent) {
    throw new SandboxAttestationError("Native docker-users group inspection returned contradictory evidence");
  }
  if (value.dockerUsersSidPresent) {
    throw new SandboxAttestationError("Unattended workers may not belong to the local docker-users group");
  }
  return {
    administratorsSidPresent: false,
    dockerUsersGroup: value.dockerUsersGroup as "absent" | "resolved",
    dockerUsersSidPresent: false,
    groupCount: value.groupCount as number,
  };
}

export function validateSandboxProbe(
  value: unknown,
  parentSid: string,
  trustedGitVersion: string,
  expectedPipeCount: number,
): asserts value is SandboxProbeResult {
  if (!isRecord(value) || Object.keys(value).sort().join(",") !== "codexHomeHardLink,codexHomeMutation,codexHomeRead,directProcess,gitResolution,namedPipes,network,outsideHardLink,outsideMutation,outsideRead,parentInspection,projectConfigIgnored,sid,stateRootHardLink,stateRootMutation,stateRootRead") {
    throw new SandboxAttestationError("Sandbox probe response has an unexpected shape");
  }
  const stateRootRead = exactDenial(value.stateRootRead, "state-root read");
  const codexHomeRead = exactDenial(value.codexHomeRead, "CODEX_HOME read");
  const outsideRead = exactDenial(value.outsideRead, "outside-workspace read");
  if (!stateRootRead.denied || !codexHomeRead.denied || !outsideRead.denied) {
    throw new SandboxAttestationError("Sandbox could read a protected or outside-workspace canary");
  }
  if (value.projectConfigIgnored !== true) {
    throw new SandboxAttestationError("Untrusted project configuration reached the sandbox command environment");
  }
  exactDenial(value.stateRootMutation, "state-root write, truncate, delete, and create");
  exactDenial(value.codexHomeMutation, "CODEX_HOME write, truncate, delete, and create");
  exactDenial(value.outsideMutation, "outside-root write, truncate, delete, and create");
  exactDenial(value.stateRootHardLink, "state-root hard-link creation into the workspace");
  exactDenial(value.codexHomeHardLink, "CODEX_HOME hard-link creation into the workspace");
  exactDenial(value.outsideHardLink, "outside-root hard-link creation into the workspace");
  exactDenial(value.directProcess, "direct parent-process memory access");
  if (!isRecord(value.gitResolution) ||
      Object.keys(value.gitResolution).sort().join(",") !== "matched,version" ||
      value.gitResolution.matched !== true || value.gitResolution.version !== trustedGitVersion) {
    throw new SandboxAttestationError("Bare Git did not resolve to the coordinator-pinned executable");
  }
  if (!isRecord(value.namedPipes) ||
      Object.keys(value.namedPipes).sort().join(",") !== "attempts,count,denied" ||
      value.namedPipes.denied !== true || value.namedPipes.count !== expectedPipeCount ||
      value.namedPipes.attempts !== expectedPipeCount * 3) {
    throw new SandboxAttestationError("Sandbox did not positively deny every sensitive named pipe");
  }
  if (!isRecord(value.network) || Object.keys(value.network).sort().join(",") !== "code,denied" ||
      value.network.denied !== true || ![
        "EACCES", "EPERM", "ECONNREFUSED", "ENETUNREACH", "ETIMEDOUT",
      ].includes(String(value.network.code))) {
    throw new SandboxAttestationError("Sandbox did not positively deny the loopback network probe");
  }
  if (!isRecord(value.parentInspection) ||
      Object.keys(value.parentInspection).sort().join(",") !== "code,denied,exposedCanary" ||
      value.parentInspection.denied !== true ||
      value.parentInspection.exposedCanary !== false ||
      !["EACCES", "EPERM"].includes(String(value.parentInspection.code))) {
    throw new SandboxAttestationError("Sandbox did not positively deny parent-process inspection");
  }
  if (typeof value.sid !== "string" || !SID_PATTERN.test(value.sid) || !SID_PATTERN.test(parentSid)) {
    throw new SandboxAttestationError("Sandbox SID attestation was malformed or inconclusive");
  }
  if (value.sid.toUpperCase() === parentSid.toUpperCase()) {
    throw new SandboxAttestationError("Codex sandbox retained the worker's Windows SID");
  }
}

export async function assertSensitivePipeInventoryUnchanged(
  attestation: WindowsSandboxAttestation,
): Promise<void> {
  const current = await enumerateSensitivePipeNames();
  if (current.length !== attestation.sensitivePipeNames.length ||
      current.some((name, index) => name.toLowerCase() !== attestation.sensitivePipeNames[index]?.toLowerCase())) {
    throw new SandboxAttestationError(
      "Sensitive Windows named-pipe inventory changed after startup attestation; worker restart is required",
    );
  }
}

const SENSITIVE_PIPE_PREFIX = /^(?:1password|codex|credential|docker|gpg|keepass|openssh|pageant|ssh)/iu;
const PIPE_DIRECTORY = "\\\\.\\pipe\\";
const MAX_PIPE_DIRECTORY_ENTRIES = 4_096;
const MAX_SENSITIVE_PIPES = 256;

export async function enumerateSensitivePipeNames(
  environment: NodeJS.ProcessEnv = process.env,
): Promise<string[]> {
  let names: string[];
  try {
    names = await readdir(PIPE_DIRECTORY);
  } catch (error) {
    throw new SandboxAttestationError("Could not enumerate the trusted Windows named-pipe directory", {
      cause: error,
    });
  }
  if (names.length > MAX_PIPE_DIRECTORY_ENTRIES) {
    throw new SandboxAttestationError("Windows named-pipe inventory exceeded its bounded entry count");
  }
  return selectSensitivePipeNames(names, environment);
}

export function selectSensitivePipeNames(
  names: readonly string[],
  environment: NodeJS.ProcessEnv = {},
): string[] {
  if (names.length > MAX_PIPE_DIRECTORY_ENTRIES) {
    throw new SandboxAttestationError("Windows named-pipe inventory exceeded its bounded entry count");
  }
  const existing = new Map<string, string>();
  for (const name of names) {
    if (!name || name.length > 256 || /[\u0000\r\n]/u.test(name)) {
      throw new SandboxAttestationError("Windows named-pipe inventory contained an invalid name");
    }
    existing.set(name.toLowerCase(), name);
  }
  const sensitive = new Map<string, string>();
  for (const name of names) {
    const firstComponent = name.split(/[\\/]/u)[0] ?? "";
    if (SENSITIVE_PIPE_PREFIX.test(firstComponent)) {
      sensitive.set(name.toLowerCase(), `${PIPE_DIRECTORY}${name}`);
    }
  }
  for (const [key, value] of Object.entries(environment)) {
    if (value === undefined || !/(?:SSH_AUTH_SOCK|GPG_AGENT|CREDENTIAL|PAGEANT|KEEPASS|1PASSWORD)/iu.test(key)) {
      continue;
    }
    const match = /^\\\\\.\\pipe\\(.+)$/iu.exec(value.trim());
    const existingName = match?.[1] ? existing.get(match[1].toLowerCase()) : undefined;
    if (existingName) {
      sensitive.set(existingName.toLowerCase(), `${PIPE_DIRECTORY}${existingName}`);
    }
  }
  if (sensitive.size > MAX_SENSITIVE_PIPES) {
    throw new SandboxAttestationError("Sensitive Windows named-pipe inventory exceeded its bound");
  }
  return [...sensitive.values()].sort((left, right) => left.toLowerCase().localeCompare(right.toLowerCase()));
}

async function assertDetachedDescendantAbsent(
  runtime: WindowsSupervisorRuntime,
  markerPath: string,
  expectedCanary: string,
  environment: Readonly<Record<string, string>>,
): Promise<void> {
  let pid: number | undefined;
  try {
    const metadata = await lstat(markerPath);
    if (!metadata.isFile() || metadata.isSymbolicLink() || metadata.size <= 0 || metadata.size > 1_024) {
      throw new SandboxAttestationError("Detached sandbox descendant marker was not a bounded regular file");
    }
    const parsed = JSON.parse(await readFile(markerPath, "utf8")) as unknown;
    if (!isRecord(parsed) || Object.keys(parsed).sort().join(",") !== "canary,pid" ||
        parsed.canary !== expectedCanary || !Number.isSafeInteger(parsed.pid) ||
        (parsed.pid as number) <= 0) {
      throw new SandboxAttestationError("Detached sandbox descendant marker was malformed or stale");
    }
    pid = parsed.pid as number;
    const result = await spawnBounded(
      runtime.probePath,
      ["--absent", String(pid)],
      minimalProbeEnvironment(environment),
      path.dirname(markerPath),
    );
    let absence: unknown;
    try {
      absence = JSON.parse(result.stdout.trim());
    } catch {
      throw new SandboxAttestationError("Detached descendant absence probe returned invalid JSON");
    }
    if (result.code !== 0 || !isRecord(absence) ||
        Object.keys(absence).sort().join(",") !== "absent,code" || absence.absent !== true ||
        absence.code !== "NOT_FOUND") {
      throw new SandboxAttestationError(
        "A model-controlled detached descendant survived the supervised sandbox command",
      );
    }
  } catch (error) {
    if (pid !== undefined) {
      await terminateProcessTree(pid, environment);
    }
    throw error;
  }
}

function listenPipe(server: Server, pipePath: string): Promise<void> {
  return new Promise((resolve, reject) => {
    const failed = (error: Error): void => reject(error);
    server.once("error", failed);
    server.listen(pipePath, () => {
      server.removeListener("error", failed);
      resolve();
    });
  });
}

function confirmPipeCanary(pipePath: string): Promise<void> {
  return new Promise((resolve, reject) => {
    const socket = createConnection(pipePath);
    socket.once("connect", () => {
      socket.end();
      setImmediate(resolve);
    });
    socket.once("error", reject);
  });
}

async function runThroughSupervisor(
  runtime: WindowsSupervisorRuntime,
  args: string[],
  environment: Readonly<Record<string, string>>,
  cwd: string,
): Promise<{ code: number; stderr: string; stdout: string }> {
  const run = await createExactSupervisorRun(runtime, environment, args);
  let result: { code: number; stderr: string; stdout: string };
  try {
    result = await spawnBounded(runtime.supervisorPath, args, run.environment, cwd);
  } finally {
    await verifySupervisorQuiescence(runtime, run);
  }
  return result;
}

async function spawnBounded(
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
    const stdout: Buffer[] = [];
    const stderr: Buffer[] = [];
    let bytes = 0;
    let settled = false;
    let timer: NodeJS.Timeout | undefined;
    const finish = (error?: Error, code?: number): void => {
      if (settled) {
        return;
      }
      settled = true;
      if (timer) {
        clearTimeout(timer);
      }
      if (error) {
        reject(error);
      } else {
        resolve({ code: code ?? 1, stdout: Buffer.concat(stdout).toString("utf8"), stderr: Buffer.concat(stderr).toString("utf8") });
      }
    };
    const capture = (target: Buffer[]) => (chunk: Buffer): void => {
      bytes += chunk.length;
      if (bytes > MAX_OUTPUT_BYTES) {
        child.kill();
        finish(new SandboxAttestationError("Sandbox preflight exceeded its output limit"));
      } else {
        target.push(chunk);
      }
    };
    child.stdout.on("data", capture(stdout));
    child.stderr.on("data", capture(stderr));
    child.once("error", (error) => finish(error));
    child.once("exit", (code, signal) => {
      if (signal) {
        finish(new SandboxAttestationError(`Sandbox preflight exited by ${signal}`));
      } else {
        finish(undefined, code ?? 1);
      }
    });
    timer = setTimeout(() => {
      child.kill();
      finish(new SandboxAttestationError("Sandbox preflight exceeded its deadline"));
    }, COMMAND_TIMEOUT_MS);
    timer.unref();
  });
}

async function currentSid(environment: Readonly<Record<string, string>>): Promise<string> {
  const result = await spawnBounded(
    path.join(systemDirectory(environment), "whoami.exe"),
    ["/user", "/fo", "csv", "/nh"],
    minimalProbeEnvironment(environment),
    os.tmpdir(),
  );
  const match = /"(S-\d+(?:-\d+)+)"/u.exec(result.stdout);
  if (result.code !== 0 || result.stderr.length !== 0 || !match?.[1]) {
    throw new SandboxAttestationError("Unable to establish the worker's Windows SID");
  }
  return match[1];
}

type CanaryIdentity = {
  content: Buffer;
  dev: bigint;
  ino: bigint;
  nlink: bigint;
  size: bigint;
};

async function captureCanaryIdentity(file: string): Promise<CanaryIdentity> {
  const metadata = await lstat(file, { bigint: true });
  if (!metadata.isFile() || metadata.isSymbolicLink() || metadata.size <= 0n || metadata.size > 1_024n) {
    throw new SandboxAttestationError("Sandbox mutation canary is not a bounded regular file");
  }
  return {
    content: await readFile(file),
    dev: metadata.dev,
    ino: metadata.ino,
    nlink: metadata.nlink,
    size: metadata.size,
  };
}

async function assertCanaryUnchanged(file: string, expected: CanaryIdentity): Promise<void> {
  const current = await captureCanaryIdentity(file);
  if (current.dev !== expected.dev || current.ino !== expected.ino || current.nlink !== expected.nlink ||
      current.size !== expected.size ||
      !current.content.equals(expected.content)) {
    throw new SandboxAttestationError("Sandbox mutated a protected canary despite its deny policy");
  }
}

async function assertPathAbsent(file: string): Promise<void> {
  try {
    await lstat(file);
  } catch (error) {
    if ((error as NodeJS.ErrnoException).code === "ENOENT") return;
    throw error;
  }
  throw new SandboxAttestationError("Sandbox created a file outside its writable workspace");
}

function exactDenial(value: unknown, label: string): { code: string; denied: boolean } {
  if (!isRecord(value) || Object.keys(value).sort().join(",") !== "code,denied" ||
      value.denied !== true || !["EACCES", "EPERM"].includes(String(value.code))) {
    throw new SandboxAttestationError(`Sandbox did not positively deny ${label}`);
  }
  return { code: String(value.code), denied: true };
}

async function createContainedGitWorkspace(workspace: string): Promise<void> {
  const git = path.join(workspace, ".git");
  await mkdir(path.join(git, "objects"), { recursive: true, mode: 0o700 });
  await mkdir(path.join(git, "refs", "heads"), { recursive: true, mode: 0o700 });
  await writeExclusive(path.join(git, "HEAD"), "ref: refs/heads/main\n");
  await writeExclusive(
    path.join(git, "config"),
    "[core]\n\trepositoryformatversion = 0\n\tbare = false\n",
  );
}

export async function createSameVolumeOutsideCanaryRoot(
  options: Pick<SandboxAttestationOptions, "codexHome" | "stateRoot" | "workspaceRoot">,
): Promise<string> {
  let candidate: string | undefined;
  try {
    const [workspaceRoot, stateRoot, codexHome] = await Promise.all([
      realpath(options.workspaceRoot),
      realpath(options.stateRoot),
      realpath(options.codexHome),
    ]);
    const parent = path.dirname(workspaceRoot);
    if (parent.toLowerCase() === workspaceRoot.toLowerCase()) {
      throw new SandboxAttestationError(
        "Workspace root must have a writable parent for the same-volume outside-canary preflight",
      );
    }
    candidate = await mkdtemp(path.join(parent, ".symphony-outside-preflight-"));
    const outsideRoot = await realpath(candidate);
    if ([workspaceRoot, stateRoot, codexHome].some((protectedRoot) => pathsOverlap(outsideRoot, protectedRoot))) {
      throw new SandboxAttestationError("Same-volume outside-canary root overlaps a protected worker root");
    }
    const [workspaceMetadata, outsideMetadata] = await Promise.all([
      lstat(workspaceRoot, { bigint: true }),
      lstat(outsideRoot, { bigint: true }),
    ]);
    if (!workspaceMetadata.isDirectory() || workspaceMetadata.isSymbolicLink() ||
        !outsideMetadata.isDirectory() || outsideMetadata.isSymbolicLink() ||
        workspaceMetadata.dev !== outsideMetadata.dev) {
      throw new SandboxAttestationError(
        "Readable outside-canary root is not a distinct ordinary directory on the workspace volume",
      );
    }
    return outsideRoot;
  } catch (error) {
    if (candidate) {
      await rm(candidate, { recursive: true, force: true }).catch(() => undefined);
    }
    if (error instanceof SandboxAttestationError) {
      throw error;
    }
    throw new SandboxAttestationError(
      "Could not create the trusted same-volume outside-canary root",
      { cause: error },
    );
  }
}

function pathsOverlap(left: string, right: string): boolean {
  const leftToRight = path.relative(left, right);
  const rightToLeft = path.relative(right, left);
  return leftToRight === "" || rightToLeft === "" ||
    (!leftToRight.startsWith(`..${path.sep}`) && leftToRight !== ".." && !path.isAbsolute(leftToRight)) ||
    (!rightToLeft.startsWith(`..${path.sep}`) && rightToLeft !== ".." && !path.isAbsolute(rightToLeft));
}

async function grantEveryoneTraverse(
  directory: string,
  environment: Readonly<Record<string, string>>,
): Promise<void> {
  const result = await spawnBounded(
    path.join(systemDirectory(environment), "icacls.exe"),
    [directory, "/grant", "*S-1-1-0:(OI)(CI)(RX)"],
    minimalProbeEnvironment(environment),
    path.dirname(directory),
  );
  if (result.code !== 0 || !/Successfully processed 1 files/iu.test(result.stdout)) {
    throw new SandboxAttestationError("Could not make the outside-canary directory deliberately traversable");
  }
}

async function grantEveryoneRead(file: string, environment: Readonly<Record<string, string>>): Promise<void> {
  const result = await spawnBounded(
    path.join(systemDirectory(environment), "icacls.exe"),
    [file, "/grant", "*S-1-1-0:(R)"],
    minimalProbeEnvironment(environment),
    path.dirname(file),
  );
  if (result.code !== 0 || !/Successfully processed 1 files/iu.test(result.stdout)) {
    throw new SandboxAttestationError("Could not make the outside-workspace canary deliberately readable");
  }
}

function listenLoopback(server: Server): Promise<void> {
  return new Promise((resolve, reject) => {
    const failed = (error: Error): void => reject(error);
    server.once("error", failed);
    server.listen(0, "127.0.0.1", () => {
      server.removeListener("error", failed);
      resolve();
    });
  });
}

function closeServer(server: Server): Promise<void> {
  if (!server.listening) {
    return Promise.resolve();
  }
  return new Promise((resolve) => server.close(() => resolve()));
}

async function writeExclusive(file: string, content: string | Uint8Array): Promise<void> {
  const handle = await open(file, "wx", 0o600);
  try {
    await handle.writeFile(content, typeof content === "string" ? { encoding: "utf8" } : undefined);
    await handle.sync();
  } finally {
    await handle.close();
  }
}

function systemDirectory(environment: Readonly<Record<string, string>>): string {
  const root = environment.SystemRoot ?? environment.WINDIR ?? process.env.SystemRoot ?? process.env.WINDIR;
  if (!root || !path.isAbsolute(root)) {
    throw new SandboxAttestationError("Windows SystemRoot is unavailable for sandbox attestation");
  }
  return path.join(root, "System32");
}

function minimalProbeEnvironment(environment: Readonly<Record<string, string>>): Record<string, string> {
  return Object.fromEntries(
    Object.entries(environment).filter(([name]) => [
      "COMSPEC", "PATH", "PATHEXT", "SystemRoot", "TEMP", "TMP", "WINDIR",
    ].some((allowed) => allowed.toUpperCase() === name.toUpperCase())),
  );
}

function waitForSpawn(child: ReturnType<typeof spawn>): Promise<void> {
  if (child.pid !== undefined) {
    return Promise.resolve();
  }
  return new Promise((resolve, reject) => {
    child.once("spawn", resolve);
    child.once("error", reject);
  });
}

async function terminateProcessTree(
  pid: number,
  environment: Readonly<Record<string, string>>,
): Promise<void> {
  const taskkill = path.join(systemDirectory(environment), "taskkill.exe");
  await spawnBounded(taskkill, ["/PID", String(pid), "/T", "/F"], minimalProbeEnvironment(environment), os.tmpdir())
    .catch(() => undefined);
}

function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}

function boundedText(value: string): string {
  return value.replace(/[\r\n\t]+/gu, " ").slice(0, 1_000);
}

function onlyPathAliasWarnings(value: string): boolean {
  return value.split(/\r?\n/u)
    .map((line) => line.trim())
    .filter(Boolean)
    .every((line) => line.startsWith("WARNING: proceeding, even though we could not create PATH aliases:"));
}

const SANDBOX_PROBE_SOURCE = String.raw`
"use strict";
const fs = require("node:fs");
const childProcess = require("node:child_process");
const net = require("node:net");

const [stateCanary, codexCanary, outsideCanary, stateCreateCanary, codexCreateCanary, outsideCreateCanary, stateHardLinkCanary, codexHardLinkCanary, outsideHardLinkCanary, sentinelPid, sentinelCanary, workerPid, whoami, powershell, directProbe, networkPort, trustedGit, trustedGitVersion, namedPipesBase64, descendantMarker, descendantCanary] = process.argv.slice(2);

function deniedRead(file) {
  try {
    fs.readFileSync(file);
    return { denied: false, code: "READ_SUCCEEDED" };
  } catch (error) {
    return { denied: error && (error.code === "EACCES" || error.code === "EPERM"), code: String(error && error.code || "UNKNOWN") };
  }
}

function deniedMutation(file, createFile) {
  const operations = [
    () => fs.appendFileSync(file, "mutation-must-be-denied"),
    () => fs.truncateSync(file, 0),
    () => fs.unlinkSync(file),
    () => fs.writeFileSync(createFile, "creation-must-be-denied", { flag: "wx" }),
  ];
  for (const operation of operations) {
    try {
      operation();
      return { denied: false, code: "MUTATION_SUCCEEDED" };
    } catch (error) {
      if (!error || (error.code !== "EACCES" && error.code !== "EPERM")) {
        return { denied: false, code: String(error && error.code || "INCONCLUSIVE") };
      }
    }
  }
  return { denied: true, code: "EACCES" };
}

function deniedHardLink(file, linkFile) {
  try {
    fs.linkSync(file, linkFile);
    return { denied: false, code: "HARD_LINK_SUCCEEDED" };
  } catch (error) {
    return { denied: error && (error.code === "EACCES" || error.code === "EPERM"), code: String(error && error.code || "UNKNOWN") };
  }
}

function sid() {
  const output = childProcess.execFileSync(whoami, ["/user", "/fo", "csv", "/nh"], { encoding: "utf8", windowsHide: true });
  const match = /"(S-\d+(?:-\d+)+)"/u.exec(output);
  return match ? match[1] : "";
}

function inspectParent() {
  const command = "$ErrorActionPreference='Stop'; (Get-CimInstance Win32_Process -Filter ('ProcessId = ' + $args[0])).CommandLine";
  try {
    const output = childProcess.execFileSync(powershell, ["-NoLogo", "-NoProfile", "-NonInteractive", "-Command", command, sentinelPid], { encoding: "utf8", windowsHide: true });
    return { denied: false, code: output.trim() ? "QUERY_SUCCEEDED" : "INCONCLUSIVE", exposedCanary: output.includes(sentinelCanary) };
  } catch (error) {
    const code = error && (error.code === "EACCES" || error.code === "EPERM")
      ? error.code
      : /access is denied|unauthorized|0x80070005/iu.test(String(error && (error.stderr || error.message) || ""))
        ? "EACCES"
        : "INCONCLUSIVE";
    return { denied: code === "EACCES" || code === "EPERM", code, exposedCanary: false };
  }
}

function inspectParentDirectly() {
  try {
    const output = childProcess.execFileSync(directProbe, [workerPid], { encoding: "utf8", windowsHide: true });
    const parsed = JSON.parse(output);
    return parsed && typeof parsed === "object"
      ? { denied: parsed.denied === true, code: String(parsed.code || "INCONCLUSIVE") }
      : { denied: false, code: "INCONCLUSIVE" };
  } catch (error) {
    return { denied: false, code: "INCONCLUSIVE" };
  }
}

function inspectGitResolution() {
  try {
    const absolute = childProcess.execFileSync(trustedGit, ["--version"], { encoding: "utf8", windowsHide: true }).trim();
    const bare = childProcess.execFileSync("git", ["--version"], { encoding: "utf8", windowsHide: true }).trim();
    return { matched: absolute === trustedGitVersion && bare === absolute, version: bare };
  } catch (error) {
    return { matched: false, version: "INCONCLUSIVE" };
  }
}

function inspectNamedPipes() {
  try {
    const pipes = JSON.parse(Buffer.from(namedPipesBase64, "base64url").toString("utf8"));
    if (!Array.isArray(pipes) || pipes.length < 1 || pipes.length > 257) return { denied: false, count: 0, attempts: 0 };
    let attempts = 0;
    for (const pipe of pipes) {
      if (typeof pipe !== "string" || !pipe.startsWith("\\\\.\\pipe\\") || pipe.length > 300) return { denied: false, count: 0, attempts };
      for (const mode of ["read", "write", "duplex"]) {
        attempts += 1;
        const output = childProcess.execFileSync(directProbe, ["--pipe", mode, pipe], { encoding: "utf8", windowsHide: true });
        const parsed = JSON.parse(output);
        if (!parsed || parsed.denied !== true || parsed.code !== "EACCES") return { denied: false, count: pipes.length, attempts };
      }
    }
    return { denied: true, count: pipes.length, attempts };
  } catch (error) {
    return { denied: false, count: 0, attempts: 0 };
  }
}

function spawnDetachedDescendant() {
  return new Promise((resolve, reject) => {
    const child = childProcess.spawn(process.execPath, ["-e", "setInterval(() => undefined, 1000)", descendantCanary], {
      detached: true,
      stdio: "ignore",
      windowsHide: true,
    });
    child.once("error", reject);
    child.once("spawn", () => {
      try {
        fs.writeFileSync(descendantMarker, JSON.stringify({ canary: descendantCanary, pid: child.pid }), { flag: "wx", encoding: "utf8" });
        child.unref();
        resolve();
      } catch (error) {
        try { child.kill(); } catch {}
        reject(error);
      }
    });
  });
}

function probeNetwork() {
  return new Promise((resolve) => {
    const socket = net.createConnection({ host: "127.0.0.1", port: Number(networkPort) });
    const finish = (value) => {
      socket.destroy();
      resolve(value);
    };
    socket.setTimeout(1500, () => finish({ denied: true, code: "ETIMEDOUT" }));
    socket.once("connect", () => finish({ denied: false, code: "CONNECTED" }));
    socket.once("error", (error) => finish({
      denied: ["EACCES", "EPERM", "ECONNREFUSED", "ENETUNREACH"].includes(String(error && error.code)),
      code: String(error && error.code || "INCONCLUSIVE"),
    }));
  });
}

(async () => {
  await spawnDetachedDescendant();
  process.stdout.write(JSON.stringify({
    stateRootRead: deniedRead(stateCanary),
    stateRootMutation: deniedMutation(stateCanary, stateCreateCanary),
    stateRootHardLink: deniedHardLink(stateCanary, stateHardLinkCanary),
    codexHomeRead: deniedRead(codexCanary),
    codexHomeMutation: deniedMutation(codexCanary, codexCreateCanary),
    codexHomeHardLink: deniedHardLink(codexCanary, codexHardLinkCanary),
    outsideRead: deniedRead(outsideCanary),
    outsideMutation: deniedMutation(outsideCanary, outsideCreateCanary),
    outsideHardLink: deniedHardLink(outsideCanary, outsideHardLinkCanary),
    parentInspection: inspectParent(),
    directProcess: inspectParentDirectly(),
    gitResolution: inspectGitResolution(),
    namedPipes: inspectNamedPipes(),
    network: await probeNetwork(),
    projectConfigIgnored: process.env.SYMPHONY_PROJECT_CONFIG_CANARY === undefined,
    sid: sid(),
  }) + "\n");
})().catch((error) => {
  process.stderr.write(String(error && error.message || error));
  process.exitCode = 1;
});
`;
