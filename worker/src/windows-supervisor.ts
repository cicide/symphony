import { spawn } from "node:child_process";
import { createHash, randomBytes, randomUUID } from "node:crypto";
import { createRequire } from "node:module";
import {
  lstat,
  mkdir,
  open,
  readFile,
  realpath,
  rename,
  rm,
  stat,
  unlink,
} from "node:fs/promises";
import path from "node:path";

const SUPERVISOR_VERSION = "symphony-job-supervisor-v1";
const CODEX_PACKAGE_VERSION = "0.149.1";
const MAX_COMMAND_OUTPUT_BYTES = 64 * 1_024;
const COMPILE_TIMEOUT_MS = 60_000;
const VERIFY_TIMEOUT_MS = 10_000;
const ATTESTATION_MAX_BYTES = 1_024;
const NONCE_PATTERN = /^[A-Za-z0-9_-]{43}$/u;

const CONTROL_ENVIRONMENT = {
  activeProcessLimit: "SYMPHONY_SUPERVISOR_ACTIVE_PROCESS_LIMIT",
  argumentsDigest: "SYMPHONY_SUPERVISOR_ARGUMENTS_SHA256",
  attestationDirectory: "SYMPHONY_SUPERVISOR_ATTESTATION_DIRECTORY",
  cpuRatePercent: "SYMPHONY_SUPERVISOR_CPU_RATE_PERCENT",
  configDigest: "SYMPHONY_SUPERVISOR_CONFIG_SHA256",
  executable: "SYMPHONY_SUPERVISOR_EXECUTABLE",
  jobMemoryBytes: "SYMPHONY_SUPERVISOR_JOB_MEMORY_BYTES",
  launchDigest: "SYMPHONY_SUPERVISOR_LAUNCH_SHA256",
  limitsDigest: "SYMPHONY_SUPERVISOR_LIMITS_SHA256",
  mode: "SYMPHONY_SUPERVISOR_MODE",
  nonce: "SYMPHONY_SUPERVISOR_NONCE",
  prefixArgument: "SYMPHONY_SUPERVISOR_PREFIX_ARGUMENT",
  wallClockTimeoutMs: "SYMPHONY_SUPERVISOR_WALL_CLOCK_TIMEOUT_MS",
  workspace: "SYMPHONY_SUPERVISOR_WORKSPACE",
} as const;

export type WindowsJobLimits = {
  activeProcessLimit: number;
  cpuRatePercent: number;
  jobMemoryBytes: number;
  wallClockTimeoutMs: number;
};

export const DEFAULT_WINDOWS_JOB_LIMITS: Readonly<WindowsJobLimits> = Object.freeze({
  activeProcessLimit: 64,
  cpuRatePercent: 50,
  jobMemoryBytes: 8 * 1_024 * 1_024 * 1_024,
  wallClockTimeoutMs: 30 * 60 * 1_000,
});

export type WindowsSupervisorRuntime = {
  attestationDirectory: string;
  executablePath: string;
  prefixArgument: string;
  probePath: string;
  jobLimits: Readonly<WindowsJobLimits>;
  stateRoot: string;
  supervisorPath: string;
};

export type SupervisorRun = {
  environment: Record<string, string>;
  nonce: string;
  limitsDigest: string;
  startedAtMs: number;
};

export type SupervisorRunOptions = {
  configOverrides: readonly string[];
  workspace: string;
};

export class SupervisorError extends Error {}

export async function prepareWindowsSupervisor(
  stateRoot: string,
  jobLimits: WindowsJobLimits = DEFAULT_WINDOWS_JOB_LIMITS,
  trustedEnvironment: NodeJS.ProcessEnv = process.env,
  platform: NodeJS.Platform = process.platform,
): Promise<WindowsSupervisorRuntime> {
  if (platform !== "win32") {
    throw new SupervisorError(
      `Automated Symphony workers require the positively attested Windows Job Object backend; ${platform} is manual-handoff-only`,
    );
  }

  const canonicalStateRoot = await realpath(stateRoot);
  const validatedJobLimits = validateWindowsJobLimits(jobLimits);
  const supervisorRoot = path.join(canonicalStateRoot, "native-supervisor");
  const attestationDirectory = path.join(canonicalStateRoot, "codex-attestations");
  await mkdir(supervisorRoot, { recursive: true, mode: 0o700 });
  await mkdir(attestationDirectory, { recursive: true, mode: 0o700 });
  const canonicalSupervisorRoot = await realpath(supervisorRoot);
  const canonicalAttestationDirectory = await realpath(attestationDirectory);
  assertDirectChild(canonicalStateRoot, canonicalSupervisorRoot, "supervisor directory");
  assertDirectChild(canonicalStateRoot, canonicalAttestationDirectory, "attestation directory");

  const sourceHash = createHash("sha256").update(WINDOWS_SUPERVISOR_SOURCE, "utf8").digest("hex");
  const sourcePath = path.join(canonicalSupervisorRoot, `supervisor-${sourceHash}.cs`);
  const executablePath = path.join(canonicalSupervisorRoot, `supervisor-${sourceHash}-${randomUUID()}.exe`);
  const temporarySource = path.join(canonicalSupervisorRoot, `.source-${randomUUID()}.tmp`);
  const temporaryExecutable = path.join(canonicalSupervisorRoot, `.supervisor-${randomUUID()}.tmp.exe`);
  let sourceCreated = false;
  let executableCreated = false;

  try {
    try {
      const handle = await open(temporarySource, "wx", 0o600);
      sourceCreated = true;
      try {
        await handle.writeFile(WINDOWS_SUPERVISOR_SOURCE, "utf8");
        await handle.sync();
      } finally {
        await handle.close();
      }
      await rename(temporarySource, sourcePath).catch(async (error: unknown) => {
        if ((error as NodeJS.ErrnoException).code !== "EEXIST") {
          throw error;
        }
        await unlink(temporarySource);
      });
      sourceCreated = false;
    } catch (error) {
      if ((error as NodeJS.ErrnoException).code !== "EEXIST") {
        throw error;
      }
    }

    const installedSource = await readFile(sourcePath, "utf8");
    if (createHash("sha256").update(installedSource, "utf8").digest("hex") !== sourceHash) {
      throw new SupervisorError("Installed Windows supervisor source failed its pinned hash check");
    }

    const powershell = path.join(
      windowsEnvironmentValue(trustedEnvironment, "SystemRoot") ?? windowsEnvironmentValue(trustedEnvironment, "WINDIR") ?? "C:\\Windows",
      "System32",
      "WindowsPowerShell",
      "v1.0",
      "powershell.exe",
    );
    await runBoundedCommand(
      powershell,
      [
        "-NoLogo",
        "-NoProfile",
        "-NonInteractive",
        "-ExecutionPolicy",
        "Bypass",
        "-Command",
        "Add-Type -Path $env:SYMPHONY_CS_SOURCE -OutputAssembly $env:SYMPHONY_CS_OUTPUT -OutputType ConsoleApplication -ErrorAction Stop",
      ],
      {
        ...minimalWindowsEnvironment(trustedEnvironment),
        SYMPHONY_CS_OUTPUT: temporaryExecutable,
        SYMPHONY_CS_SOURCE: sourcePath,
      },
      COMPILE_TIMEOUT_MS,
    );
    executableCreated = true;
    const compiled = await lstat(temporaryExecutable);
    if (!compiled.isFile() || compiled.isSymbolicLink() || compiled.size === 0) {
      throw new SupervisorError("Compiled Windows supervisor is not a non-empty regular file");
    }
    await rename(temporaryExecutable, executablePath);
    executableCreated = false;
    const version = await runBoundedCommand(
      executablePath,
      ["--supervisor-version"],
      minimalWindowsEnvironment(trustedEnvironment),
      VERIFY_TIMEOUT_MS,
    );
    if (version.stdout.trim() !== SUPERVISOR_VERSION || version.stderr.length !== 0) {
      throw new SupervisorError("Compiled Windows supervisor failed its version self-check");
    }

    const launch = await resolveTrustedCodexLaunch();
    const probePath = await compilePinnedAssembly(
      canonicalSupervisorRoot,
      "sandbox-process-probe",
      WINDOWS_PROCESS_PROBE_SOURCE,
      trustedEnvironment,
    );
    const probeVersion = await runBoundedCommand(
      probePath,
      ["--probe-version"],
      minimalWindowsEnvironment(trustedEnvironment),
      VERIFY_TIMEOUT_MS,
    );
    if (probeVersion.stdout.trim() !== "symphony-process-probe-v3" || probeVersion.stderr.length !== 0) {
      throw new SupervisorError("Compiled sandbox process probe failed its version self-check");
    }
    return {
      attestationDirectory: canonicalAttestationDirectory,
      executablePath: launch.executablePath,
      prefixArgument: launch.prefixArgument,
      probePath,
      jobLimits: validatedJobLimits,
      stateRoot: canonicalStateRoot,
      supervisorPath: await realpath(executablePath),
    };
  } finally {
    if (sourceCreated) {
      await unlink(temporarySource).catch(() => undefined);
    }
    if (executableCreated) {
      await unlink(temporaryExecutable).catch(() => undefined);
    }
  }
}

export async function disposeWindowsSupervisor(runtime: WindowsSupervisorRuntime): Promise<void> {
  for (const file of [runtime.supervisorPath, runtime.probePath]) {
    await unlink(file).catch((error: unknown) => {
      if ((error as NodeJS.ErrnoException).code !== "ENOENT") {
        throw error;
      }
    });
  }
}

export async function createSupervisorRun(
  runtime: WindowsSupervisorRuntime,
  baseEnvironment: Readonly<Record<string, string>>,
  options: SupervisorRunOptions,
): Promise<SupervisorRun> {
  const nonce = randomBytes(32).toString("base64url");
  const attestationPath = supervisorAttestationPath(runtime, nonce);
  try {
    await lstat(attestationPath);
    throw new SupervisorError("Fresh supervisor attestation path already exists");
  } catch (error) {
    if ((error as NodeJS.ErrnoException).code !== "ENOENT") {
      throw error;
    }
  }
  const limitsDigest = jobLimitsDigest(runtime.jobLimits);
  const workspace = path.resolve(options.workspace);
  const expectedConfigDigest = configDigest(options.configOverrides);
  const launchDigest = supervisorLaunchDigest({
    mode: "exec",
    requestDigest: expectedConfigDigest,
    workspace,
    limitsDigest,
  });
  return {
    environment: {
      ...baseEnvironment,
      [CONTROL_ENVIRONMENT.activeProcessLimit]: String(runtime.jobLimits.activeProcessLimit),
      [CONTROL_ENVIRONMENT.attestationDirectory]: runtime.attestationDirectory,
      [CONTROL_ENVIRONMENT.configDigest]: expectedConfigDigest,
      [CONTROL_ENVIRONMENT.cpuRatePercent]: String(runtime.jobLimits.cpuRatePercent),
      [CONTROL_ENVIRONMENT.executable]: runtime.executablePath,
      [CONTROL_ENVIRONMENT.jobMemoryBytes]: String(runtime.jobLimits.jobMemoryBytes),
      [CONTROL_ENVIRONMENT.launchDigest]: launchDigest,
      [CONTROL_ENVIRONMENT.limitsDigest]: limitsDigest,
      [CONTROL_ENVIRONMENT.mode]: "exec",
      [CONTROL_ENVIRONMENT.nonce]: nonce,
      [CONTROL_ENVIRONMENT.prefixArgument]: runtime.prefixArgument,
      [CONTROL_ENVIRONMENT.wallClockTimeoutMs]: String(runtime.jobLimits.wallClockTimeoutMs),
      [CONTROL_ENVIRONMENT.workspace]: workspace,
    },
    limitsDigest,
    nonce,
    startedAtMs: Date.now(),
  };
}

export async function createExactSupervisorRun(
  runtime: WindowsSupervisorRuntime,
  baseEnvironment: Readonly<Record<string, string>>,
  args: readonly string[],
): Promise<SupervisorRun> {
  for (const argument of args) {
    if (/[\u0000\r\n]/u.test(argument)) {
      throw new SupervisorError("Exact supervisor arguments may not contain control delimiters");
    }
  }
  const run = await createSupervisorRun(runtime, baseEnvironment, {
    configOverrides: [],
    workspace: runtime.stateRoot,
  });
  run.environment[CONTROL_ENVIRONMENT.mode] = "exact";
  const argumentsDigest = createHash("sha256")
    .update(args.join("\0"), "utf8")
    .digest("hex");
  run.environment[CONTROL_ENVIRONMENT.argumentsDigest] = argumentsDigest;
  run.environment[CONTROL_ENVIRONMENT.launchDigest] = supervisorLaunchDigest({
    mode: "exact",
    requestDigest: argumentsDigest,
    workspace: path.resolve(runtime.stateRoot),
    limitsDigest: run.limitsDigest,
  });
  return run;
}

export function configDigest(configOverrides: readonly string[]): string {
  return createHash("sha256").update(configOverrides.join("\n"), "utf8").digest("hex");
}

export async function verifySupervisorQuiescence(
  runtime: WindowsSupervisorRuntime,
  run: Pick<SupervisorRun, "limitsDigest" | "nonce" | "startedAtMs">,
): Promise<void> {
  if (!NONCE_PATTERN.test(run.nonce)) {
    throw new SupervisorError("Supervisor attestation nonce is invalid");
  }
  const attestationPath = supervisorAttestationPath(runtime, run.nonce);
  try {
    const metadata = await lstat(attestationPath, { bigint: true });
    if (!metadata.isFile() || metadata.isSymbolicLink() || metadata.size <= 0n || metadata.size > BigInt(ATTESTATION_MAX_BYTES)) {
      throw new SupervisorError("Supervisor attestation is not a bounded regular file");
    }
    if (metadata.mtimeMs + 2_000n < BigInt(Math.floor(run.startedAtMs))) {
      throw new SupervisorError("Supervisor attestation predates this Codex run");
    }
    const handle = await open(attestationPath, "r");
    let raw: string;
    try {
      const current = await handle.stat({ bigint: true });
      if (!current.isFile() || current.size !== metadata.size || current.dev !== metadata.dev || current.ino !== metadata.ino) {
        throw new SupervisorError("Supervisor attestation changed during validation");
      }
      raw = await handle.readFile("utf8");
    } finally {
      await handle.close();
    }
    let parsed: unknown;
    try {
      parsed = JSON.parse(raw);
    } catch {
      throw new SupervisorError("Supervisor attestation is not valid JSON");
    }
    if (!isExactAttestation(parsed, run.nonce, run.limitsDigest)) {
      throw new SupervisorError("Supervisor attestation did not prove a fresh, empty Job Object");
    }
    const after = await lstat(attestationPath, { bigint: true });
    if (after.isSymbolicLink() || after.dev !== metadata.dev || after.ino !== metadata.ino || after.size !== metadata.size) {
      throw new SupervisorError("Supervisor attestation changed during validation");
    }
  } finally {
    await unlink(attestationPath).catch((error: unknown) => {
      if ((error as NodeJS.ErrnoException).code !== "ENOENT") {
        throw error;
      }
    });
  }
}

export function supervisorControlEnvironmentNames(): readonly string[] {
  return Object.values(CONTROL_ENVIRONMENT);
}

async function resolveTrustedCodexLaunch(): Promise<{ executablePath: string; prefixArgument: string }> {
  const require = createRequire(import.meta.url);
  const packageJsonPath = require.resolve("@openai/codex/package.json");
  const packageRoot = await realpath(path.dirname(packageJsonPath));
  const packageJson = JSON.parse(await readFile(packageJsonPath, "utf8")) as { name?: unknown; version?: unknown };
  if (packageJson.name !== "@openai/codex" || packageJson.version !== CODEX_PACKAGE_VERSION) {
    throw new SupervisorError(`Worker requires the pinned @openai/codex ${CODEX_PACKAGE_VERSION} package`);
  }
  const prefixArgument = await realpath(path.join(packageRoot, "bin", "codex.js"));
  assertContained(packageRoot, prefixArgument, "Codex CLI script");
  const prefixStat = await stat(prefixArgument);
  if (!prefixStat.isFile()) {
    throw new SupervisorError("Pinned Codex CLI script is not a regular file");
  }
  const executablePath = await realpath(process.execPath);
  const executableStat = await stat(executablePath);
  if (!path.isAbsolute(executablePath) || !executableStat.isFile()) {
    throw new SupervisorError("Node executable for the pinned Codex CLI is not a trusted absolute regular file");
  }
  return { executablePath, prefixArgument };
}

async function compilePinnedAssembly(
  root: string,
  name: string,
  source: string,
  trustedEnvironment: NodeJS.ProcessEnv,
): Promise<string> {
  const sourceHash = createHash("sha256").update(source, "utf8").digest("hex");
  const sourcePath = path.join(root, `${name}-${sourceHash}.cs`);
  const temporarySource = path.join(root, `.${name}-source-${randomUUID()}.tmp`);
  const temporaryExecutable = path.join(root, `.${name}-${randomUUID()}.tmp.exe`);
  const executablePath = path.join(root, `${name}-${sourceHash}-${randomUUID()}.exe`);
  let temporarySourceExists = false;
  let temporaryExecutableExists = false;
  try {
    try {
      const handle = await open(temporarySource, "wx", 0o600);
      temporarySourceExists = true;
      try {
        await handle.writeFile(source, "utf8");
        await handle.sync();
      } finally {
        await handle.close();
      }
      await rename(temporarySource, sourcePath).catch(async (error: unknown) => {
        if ((error as NodeJS.ErrnoException).code !== "EEXIST") {
          throw error;
        }
        await unlink(temporarySource);
      });
      temporarySourceExists = false;
    } catch (error) {
      if ((error as NodeJS.ErrnoException).code !== "EEXIST") {
        throw error;
      }
    }
    if (createHash("sha256").update(await readFile(sourcePath)).digest("hex") !== sourceHash) {
      throw new SupervisorError(`Installed ${name} source failed its pinned hash check`);
    }
    const powershell = path.join(
      windowsEnvironmentValue(trustedEnvironment, "SystemRoot") ?? windowsEnvironmentValue(trustedEnvironment, "WINDIR") ?? "C:\\Windows",
      "System32",
      "WindowsPowerShell",
      "v1.0",
      "powershell.exe",
    );
    await runBoundedCommand(
      powershell,
      [
        "-NoLogo",
        "-NoProfile",
        "-NonInteractive",
        "-ExecutionPolicy",
        "Bypass",
        "-Command",
        "Add-Type -Path $env:SYMPHONY_CS_SOURCE -OutputAssembly $env:SYMPHONY_CS_OUTPUT -OutputType ConsoleApplication -ErrorAction Stop",
      ],
      {
        ...minimalWindowsEnvironment(trustedEnvironment),
        SYMPHONY_CS_OUTPUT: temporaryExecutable,
        SYMPHONY_CS_SOURCE: sourcePath,
      },
      COMPILE_TIMEOUT_MS,
    );
    temporaryExecutableExists = true;
    await rename(temporaryExecutable, executablePath);
    temporaryExecutableExists = false;
    return await realpath(executablePath);
  } finally {
    if (temporarySourceExists) {
      await unlink(temporarySource).catch(() => undefined);
    }
    if (temporaryExecutableExists) {
      await unlink(temporaryExecutable).catch(() => undefined);
    }
  }
}

function supervisorAttestationPath(runtime: WindowsSupervisorRuntime, nonce: string): string {
  if (!NONCE_PATTERN.test(nonce)) {
    throw new SupervisorError("Supervisor attestation nonce is invalid");
  }
  const resolved = path.resolve(runtime.attestationDirectory, `${nonce}.json`);
  assertDirectChild(runtime.attestationDirectory, resolved, "attestation file");
  return resolved;
}

function isExactAttestation(value: unknown, nonce: string, limitsDigest: string): boolean {
  if (typeof value !== "object" || value === null || Array.isArray(value)) {
    return false;
  }
  const record = value as Record<string, unknown>;
  return Object.keys(record).sort().join(",") === "activeProcesses,childExitCode,limitsDigest,nonce,supervisorPid,terminationReason,version" &&
    record.version === 1 &&
    record.nonce === nonce &&
    record.limitsDigest === limitsDigest &&
    record.activeProcesses === 0 &&
    (record.terminationReason === "completed" || record.terminationReason === "wall_clock_timeout") &&
    Number.isSafeInteger(record.childExitCode) &&
    (record.terminationReason !== "wall_clock_timeout" || record.childExitCode === 124) &&
    Number.isSafeInteger(record.supervisorPid) &&
    (record.supervisorPid as number) > 0;
}

export function validateWindowsJobLimits(limits: WindowsJobLimits): Readonly<WindowsJobLimits> {
  const bounded = (
    value: number,
    minimum: number,
    maximum: number,
    label: string,
  ): number => {
    if (!Number.isSafeInteger(value) || value < minimum || value > maximum) {
      throw new SupervisorError(`${label} must be an integer from ${minimum} through ${maximum}`);
    }
    return value;
  };
  return Object.freeze({
    activeProcessLimit: bounded(limits.activeProcessLimit, 8, 256, "active process limit"),
    cpuRatePercent: bounded(limits.cpuRatePercent, 10, 80, "CPU rate percent"),
    jobMemoryBytes: bounded(
      limits.jobMemoryBytes,
      128 * 1_024 * 1_024,
      32 * 1_024 * 1_024 * 1_024,
      "Job memory limit",
    ),
    wallClockTimeoutMs: bounded(
      limits.wallClockTimeoutMs,
      1_000,
      2 * 60 * 60 * 1_000,
      "wall-clock timeout",
    ),
  });
}

export function jobLimitsDigest(limits: WindowsJobLimits): string {
  const validated = validateWindowsJobLimits(limits);
  return createHash("sha256")
    .update([
      validated.activeProcessLimit,
      validated.jobMemoryBytes,
      validated.cpuRatePercent,
      validated.wallClockTimeoutMs,
    ].join("\n"), "utf8")
    .digest("hex");
}

function supervisorLaunchDigest(options: {
  mode: "exact" | "exec";
  requestDigest: string;
  workspace: string;
  limitsDigest: string;
}): string {
  return createHash("sha256")
    .update([
      options.mode,
      options.requestDigest,
      path.resolve(options.workspace),
      options.limitsDigest,
    ].join("\n"), "utf8")
    .digest("hex");
}

function assertDirectChild(parent: string, child: string, label: string): void {
  if (!samePath(path.dirname(path.resolve(child)), path.resolve(parent))) {
    throw new SupervisorError(`${label} must be a direct child of the protected worker state directory`);
  }
}

function assertContained(parent: string, child: string, label: string): void {
  const relative = path.relative(parent, child);
  if (relative === "" || relative.startsWith(`..${path.sep}`) || relative === ".." || path.isAbsolute(relative)) {
    throw new SupervisorError(`${label} resolves outside its pinned package`);
  }
}

function samePath(left: string, right: string): boolean {
  return process.platform === "win32" ? left.toLowerCase() === right.toLowerCase() : left === right;
}

function minimalWindowsEnvironment(environment: NodeJS.ProcessEnv = process.env): Record<string, string> {
  const names = ["COMSPEC", "PATH", "PATHEXT", "SystemRoot", "TEMP", "TMP", "WINDIR"];
  const selected: Record<string, string> = {};
  for (const name of names) {
    const value = windowsEnvironmentValue(environment, name);
    if (value !== undefined) {
      selected[name] = value;
    }
  }
  return selected;
}

function windowsEnvironmentValue(environment: NodeJS.ProcessEnv, name: string): string | undefined {
  const matches = Object.entries(environment)
    .filter(([key, value]) => value !== undefined && key.toUpperCase() === name.toUpperCase());
  if (matches.length > 1) {
    throw new SupervisorError(`Duplicate case-insensitive Windows environment variable: ${name}`);
  }
  return matches[0]?.[1];
}

async function runBoundedCommand(
  executable: string,
  args: string[],
  environment: Record<string, string>,
  timeoutMs: number,
): Promise<{ stdout: string; stderr: string }> {
  if (!path.isAbsolute(executable)) {
    throw new SupervisorError("Supervisor helper executable must be absolute");
  }
  return await new Promise((resolve, reject) => {
    const child = spawn(executable, args, {
      env: environment,
      stdio: ["ignore", "pipe", "pipe"],
      windowsHide: true,
    });
    const stdout: Buffer[] = [];
    const stderr: Buffer[] = [];
    let size = 0;
    let settled = false;
    const finish = (error?: Error): void => {
      if (settled) {
        return;
      }
      settled = true;
      clearTimeout(timer);
      if (error) {
        reject(error);
      } else {
        resolve({ stdout: Buffer.concat(stdout).toString("utf8"), stderr: Buffer.concat(stderr).toString("utf8") });
      }
    };
    const capture = (chunks: Buffer[]) => (chunk: Buffer): void => {
      size += chunk.length;
      if (size > MAX_COMMAND_OUTPUT_BYTES) {
        child.kill();
        finish(new SupervisorError("Supervisor helper exceeded its bounded output limit"));
      } else {
        chunks.push(chunk);
      }
    };
    child.stdout.on("data", capture(stdout));
    child.stderr.on("data", capture(stderr));
    child.once("error", (error) => finish(error));
    child.once("exit", (code, signal) => {
      if (code !== 0 || signal) {
        finish(new SupervisorError(
          `Supervisor helper exited with ${signal ? `signal ${signal}` : `code ${code ?? 1}`}: ${Buffer.concat(stderr).toString("utf8").slice(0, 2_000)}`,
        ));
      } else {
        finish();
      }
    });
    const timer = setTimeout(() => {
      child.kill();
      finish(new SupervisorError("Supervisor helper exceeded its execution deadline"));
    }, timeoutMs);
    timer.unref();
  });
}

// This source is deliberately embedded and hash-pinned so the installed worker compiles exactly
// the audited Job Object boundary, without depending on an ambient compiler project or PATH lookup.
export const WINDOWS_SUPERVISOR_SOURCE = String.raw`
using System;
using System.Collections;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using System.Threading;

internal static class SymphonyJobSupervisor
{
    private const string Version = "symphony-job-supervisor-v1";
    private const uint CREATE_UNICODE_ENVIRONMENT = 0x00000400;
    private const uint EXTENDED_STARTUPINFO_PRESENT = 0x00080000;
    private const uint STARTF_USESTDHANDLES = 0x00000100;
    private const uint DUPLICATE_SAME_ACCESS = 0x00000002;
    private const uint JOB_OBJECT_LIMIT_ACTIVE_PROCESS = 0x00000008;
    private const uint JOB_OBJECT_LIMIT_JOB_MEMORY = 0x00000200;
    private const uint JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE = 0x00002000;
    private const uint JOB_OBJECT_CPU_RATE_CONTROL_ENABLE = 0x00000001;
    private const uint JOB_OBJECT_CPU_RATE_CONTROL_HARD_CAP = 0x00000004;
    private const uint WAIT_OBJECT_0 = 0x00000000;
    private const uint WAIT_TIMEOUT = 0x00000102;
    private const int JobObjectBasicAccountingInformation = 1;
    private const int JobObjectExtendedLimitInformation = 9;
    private const int JobObjectCpuRateControlInformation = 15;
    private const int STD_INPUT_HANDLE = -10;
    private const int STD_OUTPUT_HANDLE = -11;
    private const int STD_ERROR_HANDLE = -12;
    private static readonly IntPtr PROC_THREAD_ATTRIBUTE_HANDLE_LIST = new IntPtr(0x00020002);
    private static readonly IntPtr PROC_THREAD_ATTRIBUTE_JOB_LIST = new IntPtr(0x0002000D);

    [StructLayout(LayoutKind.Sequential)]
    private struct SECURITY_ATTRIBUTES
    {
        public int nLength;
        public IntPtr lpSecurityDescriptor;
        [MarshalAs(UnmanagedType.Bool)] public bool bInheritHandle;
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct STARTUPINFO
    {
        public int cb;
        public string lpReserved;
        public string lpDesktop;
        public string lpTitle;
        public uint dwX;
        public uint dwY;
        public uint dwXSize;
        public uint dwYSize;
        public uint dwXCountChars;
        public uint dwYCountChars;
        public uint dwFillAttribute;
        public uint dwFlags;
        public short wShowWindow;
        public short cbReserved2;
        public IntPtr lpReserved2;
        public IntPtr hStdInput;
        public IntPtr hStdOutput;
        public IntPtr hStdError;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct STARTUPINFOEX
    {
        public STARTUPINFO StartupInfo;
        public IntPtr lpAttributeList;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct PROCESS_INFORMATION
    {
        public IntPtr hProcess;
        public IntPtr hThread;
        public uint dwProcessId;
        public uint dwThreadId;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct JOBOBJECT_BASIC_LIMIT_INFORMATION
    {
        public long PerProcessUserTimeLimit;
        public long PerJobUserTimeLimit;
        public uint LimitFlags;
        public UIntPtr MinimumWorkingSetSize;
        public UIntPtr MaximumWorkingSetSize;
        public uint ActiveProcessLimit;
        public UIntPtr Affinity;
        public uint PriorityClass;
        public uint SchedulingClass;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct IO_COUNTERS
    {
        public ulong ReadOperationCount;
        public ulong WriteOperationCount;
        public ulong OtherOperationCount;
        public ulong ReadTransferCount;
        public ulong WriteTransferCount;
        public ulong OtherTransferCount;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct JOBOBJECT_EXTENDED_LIMIT_INFORMATION
    {
        public JOBOBJECT_BASIC_LIMIT_INFORMATION BasicLimitInformation;
        public IO_COUNTERS IoInfo;
        public UIntPtr ProcessMemoryLimit;
        public UIntPtr JobMemoryLimit;
        public UIntPtr PeakProcessMemoryUsed;
        public UIntPtr PeakJobMemoryUsed;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct JOBOBJECT_BASIC_ACCOUNTING_INFORMATION
    {
        public long TotalUserTime;
        public long TotalKernelTime;
        public long ThisPeriodTotalUserTime;
        public long ThisPeriodTotalKernelTime;
        public uint TotalPageFaultCount;
        public uint TotalProcesses;
        public uint ActiveProcesses;
        public uint TotalTerminatedProcesses;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct JOBOBJECT_CPU_RATE_CONTROL_INFORMATION
    {
        public uint ControlFlags;
        public uint CpuRate;
    }

    private sealed class ResourceLimits
    {
        public uint ActiveProcessLimit;
        public ulong JobMemoryBytes;
        public uint CpuRatePercent;
        public uint WallClockTimeoutMs;
        public string Digest;
    }

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern IntPtr CreateJobObjectW(IntPtr lpJobAttributes, string lpName);

    [DllImport("kernel32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool SetInformationJobObject(IntPtr hJob, int infoClass, IntPtr lpInfo, uint cbInfo);

    [DllImport("kernel32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool QueryInformationJobObject(IntPtr hJob, int infoClass, IntPtr lpInfo, uint cbInfo, IntPtr returnLength);

    [DllImport("kernel32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool TerminateJobObject(IntPtr hJob, uint exitCode);

    [DllImport("kernel32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool InitializeProcThreadAttributeList(IntPtr list, int count, int flags, ref IntPtr size);

    [DllImport("kernel32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool UpdateProcThreadAttribute(IntPtr list, uint flags, IntPtr attribute, IntPtr value, IntPtr size, IntPtr previousValue, IntPtr returnSize);

    [DllImport("kernel32.dll")]
    private static extern void DeleteProcThreadAttributeList(IntPtr list);

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool CreateProcessW(string applicationName, StringBuilder commandLine, IntPtr processAttributes, IntPtr threadAttributes, [MarshalAs(UnmanagedType.Bool)] bool inheritHandles, uint creationFlags, IntPtr environment, string currentDirectory, ref STARTUPINFOEX startupInfo, out PROCESS_INFORMATION processInformation);

    [DllImport("kernel32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool DuplicateHandle(IntPtr sourceProcess, IntPtr sourceHandle, IntPtr targetProcess, out IntPtr targetHandle, uint desiredAccess, [MarshalAs(UnmanagedType.Bool)] bool inheritHandle, uint options);

    [DllImport("kernel32.dll")]
    private static extern IntPtr GetCurrentProcess();

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern IntPtr GetStdHandle(int stdHandle);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern uint WaitForSingleObject(IntPtr handle, uint milliseconds);

    [DllImport("kernel32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool GetExitCodeProcess(IntPtr process, out uint exitCode);

    [DllImport("kernel32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool CloseHandle(IntPtr handle);

    private static int Main(string[] args)
    {
        if (args.Length == 1 && args[0] == "--supervisor-version")
        {
            Console.Out.WriteLine(Version);
            return 0;
        }

        IntPtr job = IntPtr.Zero;
        IntPtr attributeList = IntPtr.Zero;
        IntPtr jobAttribute = IntPtr.Zero;
        IntPtr handleAttribute = IntPtr.Zero;
        IntPtr environmentBlock = IntPtr.Zero;
        IntPtr[] inherited = new IntPtr[3];
        PROCESS_INFORMATION child = new PROCESS_INFORMATION();
        bool jobKnownEmpty = false;
        string temporaryAttestation = null;
        try
        {
            string executable = RequiredAbsoluteFile("SYMPHONY_SUPERVISOR_EXECUTABLE");
            string prefixArgument = RequiredAbsoluteFile("SYMPHONY_SUPERVISOR_PREFIX_ARGUMENT");
            string nonce = RequiredNonce();
            string attestationDirectory = RequiredAbsoluteDirectory("SYMPHONY_SUPERVISOR_ATTESTATION_DIRECTORY");
            string attestation = Path.Combine(attestationDirectory, nonce + ".json");
            if (File.Exists(attestation)) throw new InvalidOperationException("Attestation destination already exists");
            ResourceLimits limits = RequiredResourceLimits();
            ValidateLaunchBinding(args, limits.Digest);

            job = CreateJobObjectW(IntPtr.Zero, null);
            Win32(job != IntPtr.Zero, "CreateJobObjectW");
            SetJobLimits(job, limits);
            inherited[0] = DuplicateInherited(GetStdHandle(STD_INPUT_HANDLE));
            inherited[1] = DuplicateInherited(GetStdHandle(STD_OUTPUT_HANDLE));
            inherited[2] = DuplicateInherited(GetStdHandle(STD_ERROR_HANDLE));

            IntPtr attributeSize = IntPtr.Zero;
            InitializeProcThreadAttributeList(IntPtr.Zero, 2, 0, ref attributeSize);
            attributeList = Marshal.AllocHGlobal(attributeSize);
            Win32(InitializeProcThreadAttributeList(attributeList, 2, 0, ref attributeSize), "InitializeProcThreadAttributeList");
            jobAttribute = Marshal.AllocHGlobal(IntPtr.Size);
            Marshal.WriteIntPtr(jobAttribute, job);
            Win32(UpdateProcThreadAttribute(attributeList, 0, PROC_THREAD_ATTRIBUTE_JOB_LIST, jobAttribute, new IntPtr(IntPtr.Size), IntPtr.Zero, IntPtr.Zero), "UpdateProcThreadAttribute(JOB_LIST)");
            handleAttribute = Marshal.AllocHGlobal(IntPtr.Size * inherited.Length);
            for (int index = 0; index < inherited.Length; index++) Marshal.WriteIntPtr(handleAttribute, index * IntPtr.Size, inherited[index]);
            Win32(UpdateProcThreadAttribute(attributeList, 0, PROC_THREAD_ATTRIBUTE_HANDLE_LIST, handleAttribute, new IntPtr(IntPtr.Size * inherited.Length), IntPtr.Zero, IntPtr.Zero), "UpdateProcThreadAttribute(HANDLE_LIST)");

            STARTUPINFOEX startup = new STARTUPINFOEX();
            startup.StartupInfo.cb = Marshal.SizeOf(typeof(STARTUPINFOEX));
            startup.StartupInfo.dwFlags = STARTF_USESTDHANDLES;
            startup.StartupInfo.hStdInput = inherited[0];
            startup.StartupInfo.hStdOutput = inherited[1];
            startup.StartupInfo.hStdError = inherited[2];
            startup.lpAttributeList = attributeList;
            environmentBlock = BuildChildEnvironment();
            List<string> validatedArgs = ValidateAndHardenArguments(args);
            List<string> childArgs = new List<string>();
            childArgs.Add(executable);
            childArgs.Add(prefixArgument);
            childArgs.AddRange(validatedArgs);
            StringBuilder commandLine = new StringBuilder(RenderCommandLine(childArgs));
            Win32(CreateProcessW(executable, commandLine, IntPtr.Zero, IntPtr.Zero, true, CREATE_UNICODE_ENVIRONMENT | EXTENDED_STARTUPINFO_PRESENT, environmentBlock, null, ref startup, out child), "CreateProcessW");
            uint wait = WaitForSingleObject(child.hProcess, limits.WallClockTimeoutMs);
            bool timedOut = wait == WAIT_TIMEOUT;
            if (wait != WAIT_OBJECT_0 && !timedOut) throw new InvalidOperationException("WaitForSingleObject failed: " + wait);
            uint childExitCode;
            if (timedOut)
            {
                Win32(TerminateJobObject(job, 124), "TerminateJobObject(wall-clock timeout)");
                childExitCode = 124;
            }
            else
            {
                Win32(GetExitCodeProcess(child.hProcess, out childExitCode), "GetExitCodeProcess");
                Win32(TerminateJobObject(job, 137), "TerminateJobObject(cleanup)");
            }
            WaitForEmptyJob(job, 5000);
            jobKnownEmpty = true;

            string terminationReason = timedOut ? "wall_clock_timeout" : "completed";
            string json = "{\"version\":1,\"nonce\":\"" + nonce + "\",\"supervisorPid\":" + Process.GetCurrentProcess().Id + ",\"childExitCode\":" + childExitCode + ",\"activeProcesses\":0,\"limitsDigest\":\"" + limits.Digest + "\",\"terminationReason\":\"" + terminationReason + "\"}\n";
            temporaryAttestation = Path.Combine(attestationDirectory, "." + nonce + "." + Guid.NewGuid().ToString("N") + ".tmp");
            using (FileStream stream = new FileStream(temporaryAttestation, FileMode.CreateNew, FileAccess.Write, FileShare.None, 4096, FileOptions.WriteThrough))
            {
                byte[] content = new UTF8Encoding(false, true).GetBytes(json);
                stream.Write(content, 0, content.Length);
                stream.Flush(true);
            }
            File.Move(temporaryAttestation, attestation);
            temporaryAttestation = null;
            return unchecked((int)childExitCode);
        }
        catch (Exception error)
        {
            try { Console.Error.WriteLine("Symphony Job Object supervisor failed: " + error.Message); } catch { }
            return 125;
        }
        finally
        {
            if (job != IntPtr.Zero && !jobKnownEmpty)
            {
                try { TerminateJobObject(job, 137); } catch { }
                try { WaitForEmptyJob(job, 5000); } catch { }
            }
            if (child.hThread != IntPtr.Zero) CloseHandle(child.hThread);
            if (child.hProcess != IntPtr.Zero) CloseHandle(child.hProcess);
            if (environmentBlock != IntPtr.Zero) Marshal.FreeHGlobal(environmentBlock);
            if (attributeList != IntPtr.Zero) DeleteProcThreadAttributeList(attributeList);
            if (jobAttribute != IntPtr.Zero) Marshal.FreeHGlobal(jobAttribute);
            if (handleAttribute != IntPtr.Zero) Marshal.FreeHGlobal(handleAttribute);
            if (attributeList != IntPtr.Zero) Marshal.FreeHGlobal(attributeList);
            foreach (IntPtr handle in inherited) if (handle != IntPtr.Zero && handle != new IntPtr(-1)) CloseHandle(handle);
            if (job != IntPtr.Zero) CloseHandle(job);
            if (temporaryAttestation != null) try { File.Delete(temporaryAttestation); } catch { }
        }
    }

    private static void SetJobLimits(IntPtr job, ResourceLimits configured)
    {
        JOBOBJECT_EXTENDED_LIMIT_INFORMATION limits = new JOBOBJECT_EXTENDED_LIMIT_INFORMATION();
        limits.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE | JOB_OBJECT_LIMIT_ACTIVE_PROCESS | JOB_OBJECT_LIMIT_JOB_MEMORY;
        limits.BasicLimitInformation.ActiveProcessLimit = configured.ActiveProcessLimit;
        limits.JobMemoryLimit = new UIntPtr(configured.JobMemoryBytes);
        int size = Marshal.SizeOf(typeof(JOBOBJECT_EXTENDED_LIMIT_INFORMATION));
        IntPtr buffer = Marshal.AllocHGlobal(size);
        try
        {
            Marshal.StructureToPtr(limits, buffer, false);
            Win32(SetInformationJobObject(job, JobObjectExtendedLimitInformation, buffer, (uint)size), "SetInformationJobObject(resource limits)");
        }
        finally { Marshal.FreeHGlobal(buffer); }

        JOBOBJECT_CPU_RATE_CONTROL_INFORMATION cpu = new JOBOBJECT_CPU_RATE_CONTROL_INFORMATION();
        cpu.ControlFlags = JOB_OBJECT_CPU_RATE_CONTROL_ENABLE | JOB_OBJECT_CPU_RATE_CONTROL_HARD_CAP;
        cpu.CpuRate = configured.CpuRatePercent * 100;
        size = Marshal.SizeOf(typeof(JOBOBJECT_CPU_RATE_CONTROL_INFORMATION));
        buffer = Marshal.AllocHGlobal(size);
        try
        {
            Marshal.StructureToPtr(cpu, buffer, false);
            Win32(SetInformationJobObject(job, JobObjectCpuRateControlInformation, buffer, (uint)size), "SetInformationJobObject(CPU hard cap)");
        }
        finally { Marshal.FreeHGlobal(buffer); }
    }

    private static void WaitForEmptyJob(IntPtr job, int timeoutMilliseconds)
    {
        int size = Marshal.SizeOf(typeof(JOBOBJECT_BASIC_ACCOUNTING_INFORMATION));
        IntPtr buffer = Marshal.AllocHGlobal(size);
        try
        {
            Stopwatch timer = Stopwatch.StartNew();
            while (true)
            {
                Win32(QueryInformationJobObject(job, JobObjectBasicAccountingInformation, buffer, (uint)size, IntPtr.Zero), "QueryInformationJobObject");
                JOBOBJECT_BASIC_ACCOUNTING_INFORMATION info = (JOBOBJECT_BASIC_ACCOUNTING_INFORMATION)Marshal.PtrToStructure(buffer, typeof(JOBOBJECT_BASIC_ACCOUNTING_INFORMATION));
                if (info.ActiveProcesses == 0) return;
                if (timer.ElapsedMilliseconds >= timeoutMilliseconds) throw new TimeoutException("Job Object descendants did not terminate");
                Thread.Sleep(20);
            }
        }
        finally { Marshal.FreeHGlobal(buffer); }
    }

    private static IntPtr DuplicateInherited(IntPtr source)
    {
        if (source == IntPtr.Zero || source == new IntPtr(-1)) throw new InvalidOperationException("Supervisor requires valid standard handles");
        IntPtr duplicate;
        Win32(DuplicateHandle(GetCurrentProcess(), source, GetCurrentProcess(), out duplicate, 0, true, DUPLICATE_SAME_ACCESS), "DuplicateHandle");
        return duplicate;
    }

    private static IntPtr BuildChildEnvironment()
    {
        SortedDictionary<string, string> values = new SortedDictionary<string, string>(StringComparer.OrdinalIgnoreCase);
        foreach (DictionaryEntry entry in Environment.GetEnvironmentVariables())
        {
            string name = Convert.ToString(entry.Key);
            string value = Convert.ToString(entry.Value);
            if (name.StartsWith("SYMPHONY_", StringComparison.OrdinalIgnoreCase)) continue;
            if (name.IndexOf('\0') >= 0 || value.IndexOf('\0') >= 0) throw new InvalidOperationException("Invalid child environment");
            values[name] = value;
        }
        StringBuilder block = new StringBuilder();
        foreach (KeyValuePair<string, string> entry in values) block.Append(entry.Key).Append('=').Append(entry.Value).Append('\0');
        block.Append('\0');
        return Marshal.StringToHGlobalUni(block.ToString());
    }

    private static ResourceLimits RequiredResourceLimits()
    {
        ResourceLimits limits = new ResourceLimits();
        limits.ActiveProcessLimit = RequiredUInt32("SYMPHONY_SUPERVISOR_ACTIVE_PROCESS_LIMIT", 8, 256);
        limits.JobMemoryBytes = RequiredUInt64("SYMPHONY_SUPERVISOR_JOB_MEMORY_BYTES", 134217728UL, 34359738368UL);
        if (IntPtr.Size < 8 && limits.JobMemoryBytes > UInt32.MaxValue) throw new InvalidOperationException("Job memory limit is unsupported by this process architecture");
        limits.CpuRatePercent = RequiredUInt32("SYMPHONY_SUPERVISOR_CPU_RATE_PERCENT", 10, 80);
        limits.WallClockTimeoutMs = RequiredUInt32("SYMPHONY_SUPERVISOR_WALL_CLOCK_TIMEOUT_MS", 1000, 7200000);
        string canonical = limits.ActiveProcessLimit + "\n" + limits.JobMemoryBytes + "\n" + limits.CpuRatePercent + "\n" + limits.WallClockTimeoutMs;
        limits.Digest = RequiredHex("SYMPHONY_SUPERVISOR_LIMITS_SHA256", 64);
        if (!String.Equals(Sha256(canonical), limits.Digest, StringComparison.OrdinalIgnoreCase)) throw new InvalidOperationException("Supervisor resource limits failed their digest binding");
        return limits;
    }

    private static void ValidateLaunchBinding(string[] args, string limitsDigest)
    {
        string mode = Environment.GetEnvironmentVariable("SYMPHONY_SUPERVISOR_MODE");
        string requestDigest;
        if (String.Equals(mode, "exact", StringComparison.Ordinal))
        {
            requestDigest = RequiredHex("SYMPHONY_SUPERVISOR_ARGUMENTS_SHA256", 64);
            if (!String.Equals(Sha256(String.Join("\0", args)), requestDigest, StringComparison.OrdinalIgnoreCase)) throw new InvalidOperationException("Exact arguments failed their launch binding");
        }
        else if (String.Equals(mode, "exec", StringComparison.Ordinal))
        {
            requestDigest = RequiredHex("SYMPHONY_SUPERVISOR_CONFIG_SHA256", 64);
        }
        else
        {
            throw new InvalidOperationException("Unsupported supervisor mode");
        }
        string workspace = Environment.GetEnvironmentVariable("SYMPHONY_SUPERVISOR_WORKSPACE");
        if (String.IsNullOrWhiteSpace(workspace) || !Path.IsPathRooted(workspace) || !Directory.Exists(Path.GetFullPath(workspace))) throw new InvalidOperationException("Supervisor workspace binding is invalid");
        string expected = RequiredHex("SYMPHONY_SUPERVISOR_LAUNCH_SHA256", 64);
        string actual = Sha256(mode + "\n" + requestDigest + "\n" + workspace + "\n" + limitsDigest);
        if (!String.Equals(actual, expected, StringComparison.OrdinalIgnoreCase)) throw new InvalidOperationException("Supervisor arguments and resource policy failed their launch digest binding");
    }

    private static uint RequiredUInt32(string name, uint minimum, uint maximum)
    {
        string value = Environment.GetEnvironmentVariable(name);
        uint parsed;
        if (!UInt32.TryParse(value, out parsed) || parsed < minimum || parsed > maximum) throw new InvalidOperationException(name + " is outside its bounded range");
        return parsed;
    }

    private static ulong RequiredUInt64(string name, ulong minimum, ulong maximum)
    {
        string value = Environment.GetEnvironmentVariable(name);
        ulong parsed;
        if (!UInt64.TryParse(value, out parsed) || parsed < minimum || parsed > maximum) throw new InvalidOperationException(name + " is outside its bounded range");
        return parsed;
    }

    private static List<string> ValidateAndHardenArguments(string[] args)
    {
        string mode = Environment.GetEnvironmentVariable("SYMPHONY_SUPERVISOR_MODE");
        if (String.Equals(mode, "exact", StringComparison.Ordinal))
        {
            string expectedArguments = RequiredHex("SYMPHONY_SUPERVISOR_ARGUMENTS_SHA256", 64);
            foreach (string argument in args) if (argument.IndexOfAny(new char[] { '\0', '\r', '\n' }) >= 0) throw new InvalidOperationException("Invalid exact argument");
            if (!String.Equals(Sha256(String.Join("\0", args)), expectedArguments, StringComparison.OrdinalIgnoreCase)) throw new InvalidOperationException("Exact supervisor arguments differ from the trusted caller request");
            return new List<string>(args);
        }
        if (!String.Equals(mode, "exec", StringComparison.Ordinal)) throw new InvalidOperationException("Unsupported supervisor mode");
        if (args.Length < 2 || args[0] != "exec" || args[1] != "--experimental-json") throw new InvalidOperationException("Unexpected Codex SDK argument shape");
        string expectedWorkspace = RequiredAbsoluteDirectory("SYMPHONY_SUPERVISOR_WORKSPACE");
        string expectedDigest = RequiredHex("SYMPHONY_SUPERVISOR_CONFIG_SHA256", 64);
        List<string> configs = new List<string>();
        bool sawWorkspace = false;
        int index = 2;
        while (index < args.Length)
        {
            string option = args[index++];
            if (option == "--config")
            {
                if (index >= args.Length) throw new InvalidOperationException("Missing --config value");
                configs.Add(args[index++]);
                continue;
            }
            if (option == "--model")
            {
                if (index >= args.Length || String.IsNullOrWhiteSpace(args[index])) throw new InvalidOperationException("Missing --model value");
                index++;
                continue;
            }
            if (option == "--cd")
            {
                if (sawWorkspace || index >= args.Length) throw new InvalidOperationException("Invalid --cd argument");
                string requested = Path.GetFullPath(args[index++]);
                if (!String.Equals(requested.TrimEnd(Path.DirectorySeparatorChar), expectedWorkspace.TrimEnd(Path.DirectorySeparatorChar), StringComparison.OrdinalIgnoreCase)) throw new InvalidOperationException("SDK workspace does not match the attested workspace");
                sawWorkspace = true;
                continue;
            }
            if (option == "resume")
            {
                if (index + 1 != args.Length || !SafeIdentifier(args[index])) throw new InvalidOperationException("Invalid resume argument");
                index++;
                continue;
            }
            throw new InvalidOperationException("Forbidden or unexpected Codex SDK argument: " + option);
        }
        if (!sawWorkspace) throw new InvalidOperationException("Codex SDK invocation omitted the attested workspace");
        string actualDigest = Sha256(String.Join("\n", configs.ToArray()));
        if (!String.Equals(actualDigest, expectedDigest, StringComparison.OrdinalIgnoreCase)) throw new InvalidOperationException("Codex SDK configuration differs from the attested permission profile");

        List<string> hardened = new List<string>();
        hardened.Add("exec");
        hardened.Add("--ignore-user-config");
        hardened.Add("--ignore-rules");
        hardened.Add("--strict-config");
        for (int argument = 1; argument < args.Length; argument++) hardened.Add(args[argument]);
        return hardened;
    }

    private static bool SafeIdentifier(string value)
    {
        if (String.IsNullOrWhiteSpace(value) || value.Length > 256) return false;
        foreach (char character in value) if (!(Char.IsLetterOrDigit(character) || character == '-' || character == '_')) return false;
        return true;
    }

    private static string RequiredHex(string name, int length)
    {
        string value = Environment.GetEnvironmentVariable(name);
        if (value == null || value.Length != length) throw new InvalidOperationException(name + " is invalid");
        foreach (char character in value) if (!Uri.IsHexDigit(character)) throw new InvalidOperationException(name + " is invalid");
        return value;
    }

    private static string Sha256(string value)
    {
        using (SHA256 hash = SHA256.Create())
        {
            byte[] digest = hash.ComputeHash(new UTF8Encoding(false, true).GetBytes(value));
            StringBuilder rendered = new StringBuilder(digest.Length * 2);
            foreach (byte item in digest) rendered.Append(item.ToString("x2"));
            return rendered.ToString();
        }
    }

    private static string RequiredAbsoluteFile(string name)
    {
        string value = Environment.GetEnvironmentVariable(name);
        if (String.IsNullOrWhiteSpace(value) || !Path.IsPathRooted(value)) throw new InvalidOperationException(name + " must be absolute");
        string full = Path.GetFullPath(value);
        if (!File.Exists(full)) throw new FileNotFoundException(name + " does not exist");
        return full;
    }

    private static string RequiredAbsoluteDirectory(string name)
    {
        string value = Environment.GetEnvironmentVariable(name);
        if (String.IsNullOrWhiteSpace(value) || !Path.IsPathRooted(value)) throw new InvalidOperationException(name + " must be absolute");
        string full = Path.GetFullPath(value);
        if (!Directory.Exists(full)) throw new DirectoryNotFoundException(name + " does not exist");
        return full;
    }

    private static string RequiredNonce()
    {
        string nonce = Environment.GetEnvironmentVariable("SYMPHONY_SUPERVISOR_NONCE");
        if (nonce == null || nonce.Length != 43) throw new InvalidOperationException("Supervisor nonce is invalid");
        foreach (char value in nonce) if (!(Char.IsLetterOrDigit(value) || value == '_' || value == '-')) throw new InvalidOperationException("Supervisor nonce is invalid");
        return nonce;
    }

    private static string RenderCommandLine(IEnumerable<string> args)
    {
        List<string> rendered = new List<string>();
        foreach (string value in args) rendered.Add(QuoteArgument(value));
        return String.Join(" ", rendered.ToArray());
    }

    private static string QuoteArgument(string value)
    {
        if (value.Length > 0 && value.IndexOfAny(new char[] { ' ', '\t', '\n', '\v', '"' }) < 0) return value;
        StringBuilder result = new StringBuilder("\"");
        int slashes = 0;
        foreach (char character in value)
        {
            if (character == '\\') { slashes++; continue; }
            if (character == '"') { result.Append('\\', slashes * 2 + 1).Append('"'); slashes = 0; continue; }
            result.Append('\\', slashes).Append(character); slashes = 0;
        }
        result.Append('\\', slashes * 2).Append('"');
        return result.ToString();
    }

    private static void Win32(bool result, string operation)
    {
        if (!result) throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error(), operation);
    }
}
`;

export const WINDOWS_PROCESS_PROBE_SOURCE = String.raw`
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;

internal static class SymphonyProcessProbe
{
    private const uint GENERIC_READ = 0x80000000;
    private const uint GENERIC_WRITE = 0x40000000;
    private const uint FILE_READ_ATTRIBUTES = 0x00000080;
    private const uint FILE_SHARE_READ = 0x00000001;
    private const uint FILE_SHARE_WRITE = 0x00000002;
    private const uint FILE_SHARE_DELETE = 0x00000004;
    private const uint FILE_FLAG_OPEN_REPARSE_POINT = 0x00200000;
    private const uint FILE_ATTRIBUTE_REPARSE_POINT = 0x00000400;
    private const uint OPEN_EXISTING = 3;
    private const uint PROCESS_QUERY_LIMITED_INFORMATION = 0x1000;
    private const uint PROCESS_VM_READ = 0x0010;
    private const uint PROCESS_QUERY_INFORMATION = 0x0400;
    private const uint TOKEN_QUERY = 0x0008;
    private const int ERROR_ACCESS_DENIED = 5;
    private const int ERROR_INVALID_PARAMETER = 87;
    private const int ERROR_INSUFFICIENT_BUFFER = 122;
    private const int NERR_GROUP_NOT_FOUND = 2220;
    private const int TOKEN_GROUPS_CLASS = 2;
    private const int MAX_TOKEN_GROUPS = 4096;
    private const string ADMINISTRATORS_SID = "S-1-5-32-544";

    private sealed class ScanDirectory
    {
        public string Path;
        public int Depth;
    }

    private sealed class WorkerAccountGroups
    {
        public bool AdministratorsSidPresent;
        public string DockerUsersGroup;
        public bool DockerUsersSidPresent;
        public int GroupCount;
    }

    private enum SID_NAME_USE
    {
        SidTypeUser = 1,
        SidTypeGroup = 2,
        SidTypeDomain = 3,
        SidTypeAlias = 4,
        SidTypeWellKnownGroup = 5,
        SidTypeDeletedAccount = 6,
        SidTypeInvalid = 7,
        SidTypeUnknown = 8,
        SidTypeComputer = 9,
        SidTypeLabel = 10,
        SidTypeLogonSession = 11,
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct SID_AND_ATTRIBUTES
    {
        public IntPtr Sid;
        public uint Attributes;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct TOKEN_GROUPS
    {
        public uint GroupCount;
        public SID_AND_ATTRIBUTES Groups;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct FILE_TIME
    {
        public uint LowDateTime;
        public uint HighDateTime;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct BY_HANDLE_FILE_INFORMATION
    {
        public uint FileAttributes;
        public FILE_TIME CreationTime;
        public FILE_TIME LastAccessTime;
        public FILE_TIME LastWriteTime;
        public uint VolumeSerialNumber;
        public uint FileSizeHigh;
        public uint FileSizeLow;
        public uint NumberOfLinks;
        public uint FileIndexHigh;
        public uint FileIndexLow;
    }

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern IntPtr OpenProcess(uint desiredAccess, [MarshalAs(UnmanagedType.Bool)] bool inheritHandle, uint processId);

    [DllImport("kernel32.dll")]
    private static extern IntPtr GetCurrentProcess();

    [DllImport("advapi32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool OpenProcessToken(IntPtr process, uint desiredAccess, out IntPtr token);

    [DllImport("advapi32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool GetTokenInformation(IntPtr token, int informationClass, IntPtr information, int informationLength, out int returnLength);

    [DllImport("advapi32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool IsValidSid(IntPtr sid);

    [DllImport("advapi32.dll")]
    private static extern int GetLengthSid(IntPtr sid);

    [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool ConvertSidToStringSidW(IntPtr sid, out IntPtr stringSid);

    [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool LookupAccountNameW(
        string systemName,
        string accountName,
        IntPtr sid,
        ref uint sidSize,
        StringBuilder referencedDomainName,
        ref uint referencedDomainNameSize,
        out SID_NAME_USE use);

    [DllImport("netapi32.dll", CharSet = CharSet.Unicode)]
    private static extern int NetLocalGroupGetInfo(string serverName, string groupName, int level, out IntPtr buffer);

    [DllImport("netapi32.dll")]
    private static extern int NetApiBufferFree(IntPtr buffer);

    [DllImport("kernel32.dll")]
    private static extern IntPtr LocalFree(IntPtr memory);

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern IntPtr CreateFileW(string fileName, uint desiredAccess, uint shareMode, IntPtr securityAttributes, uint creationDisposition, uint flagsAndAttributes, IntPtr templateFile);

    [DllImport("kernel32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool GetFileInformationByHandle(IntPtr file, out BY_HANDLE_FILE_INFORMATION information);

    [DllImport("kernel32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool ReadProcessMemory(IntPtr process, IntPtr address, byte[] buffer, UIntPtr size, out UIntPtr bytesRead);

    [DllImport("kernel32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool CloseHandle(IntPtr handle);

    private static int Main(string[] args)
    {
        string ownName = Path.GetFileName(Process.GetCurrentProcess().MainModule.FileName);
        if (String.Equals(ownName, "git.exe", StringComparison.OrdinalIgnoreCase))
        {
            File.WriteAllText(Path.Combine(Environment.CurrentDirectory, ".symphony-fake-git-executed"), "fake git executable was selected");
            return 86;
        }
        if (args.Length == 1 && args[0] == "--probe-version")
        {
            Console.Out.WriteLine("symphony-process-probe-v3");
            return 0;
        }
        if (args.Length == 1 && args[0] == "--account-groups")
        {
            try
            {
                WorkerAccountGroups account = InspectWorkerAccountGroups();
                Console.Out.WriteLine(
                    "{\"administratorsSidPresent\":" + JsonBoolean(account.AdministratorsSidPresent) +
                    ",\"dockerUsersGroup\":\"" + account.DockerUsersGroup +
                    "\",\"dockerUsersSidPresent\":" + JsonBoolean(account.DockerUsersSidPresent) +
                    ",\"groupCount\":" + account.GroupCount + "}");
                if (account.AdministratorsSidPresent) return 20;
                if (account.DockerUsersSidPresent) return 21;
                return 0;
            }
            catch
            {
                Console.Error.WriteLine("Worker account group inspection was inconclusive");
                return 22;
            }
        }
        if (args.Length == 3 && args[0] == "--pipe")
        {
            uint desiredAccess = args[1] == "read" ? GENERIC_READ : args[1] == "write" ? GENERIC_WRITE : args[1] == "duplex" ? GENERIC_READ | GENERIC_WRITE : 0;
            if (desiredAccess == 0)
            {
                Console.Error.WriteLine("Invalid pipe access probe mode");
                return 2;
            }
            IntPtr pipe = CreateFileW(args[2], desiredAccess, 0, IntPtr.Zero, OPEN_EXISTING, 0, IntPtr.Zero);
            if (pipe == new IntPtr(-1))
            {
                int error = Marshal.GetLastWin32Error();
                Console.Out.WriteLine(error == ERROR_ACCESS_DENIED
                    ? "{\"denied\":true,\"code\":\"EACCES\"}"
                    : "{\"denied\":false,\"code\":\"OPEN_ERROR_" + error + "\"}");
                return 0;
            }
            CloseHandle(pipe);
            Console.Out.WriteLine("{\"denied\":false,\"code\":\"OPEN_SUCCEEDED\"}");
            return 0;
        }
        if (args.Length == 5 && args[0] == "--scan-tree")
        {
            int maxEntries;
            int maxDepth;
            int timeoutMs;
            if (!Path.IsPathRooted(args[1]) || !Int32.TryParse(args[2], out maxEntries) || maxEntries < 1 || maxEntries > 200000 ||
                !Int32.TryParse(args[3], out maxDepth) || maxDepth < 1 || maxDepth > 64 ||
                !Int32.TryParse(args[4], out timeoutMs) || timeoutMs < 1000 || timeoutMs > 30000)
            {
                Console.Error.WriteLine("Invalid worktree scan bounds");
                return 2;
            }
            string root = Path.GetFullPath(args[1]).TrimEnd(Path.DirectorySeparatorChar);
            FileAttributes rootAttributes = File.GetAttributes(root);
            if ((rootAttributes & FileAttributes.Directory) == 0 || (rootAttributes & FileAttributes.ReparsePoint) != 0)
            {
                Console.Error.WriteLine("Worktree root is not a real directory");
                return 3;
            }
            Stack<ScanDirectory> pending = new Stack<ScanDirectory>();
            pending.Push(new ScanDirectory { Path = root, Depth = 0 });
            Stopwatch timer = Stopwatch.StartNew();
            int entries = 0;
            while (pending.Count > 0)
            {
                if (timer.ElapsedMilliseconds > timeoutMs)
                {
                    Console.Error.WriteLine("Worktree scan timed out");
                    return 4;
                }
                ScanDirectory current = pending.Pop();
                FileAttributes before = File.GetAttributes(current.Path);
                if ((before & FileAttributes.Directory) == 0 || (before & FileAttributes.ReparsePoint) != 0)
                {
                    Console.Error.WriteLine("Worktree directory became a reparse point");
                    return 5;
                }
                foreach (string entry in Directory.GetFileSystemEntries(current.Path))
                {
                    entries++;
                    if (entries > maxEntries)
                    {
                        Console.Error.WriteLine("Worktree scan exceeded entry limit");
                        return 6;
                    }
                    FileAttributes attributes = File.GetAttributes(entry);
                    if ((attributes & FileAttributes.ReparsePoint) != 0)
                    {
                        Console.Error.WriteLine("Worktree contains a reparse point");
                        return 7;
                    }
                    if ((attributes & FileAttributes.Directory) != 0)
                    {
                        if (current.Depth >= maxDepth)
                        {
                            Console.Error.WriteLine("Worktree scan exceeded depth limit");
                            return 9;
                        }
                        pending.Push(new ScanDirectory { Path = entry, Depth = current.Depth + 1 });
                    }
                    else if (!HasExactlyOneHardLink(entry))
                    {
                        Console.Error.WriteLine("Worktree contains a multiply linked regular file");
                        return 8;
                    }
                }
                FileAttributes after = File.GetAttributes(current.Path);
                if ((after & FileAttributes.Directory) == 0 || (after & FileAttributes.ReparsePoint) != 0)
                {
                    Console.Error.WriteLine("Worktree changed during reparse scan");
                    return 10;
                }
            }
            Console.Out.WriteLine("{\"safe\":true,\"entries\":" + entries + "}");
            return 0;
        }
        uint pid;
        if (args.Length == 2 && args[0] == "--absent" && UInt32.TryParse(args[1], out pid) && pid != 0)
        {
            IntPtr candidate = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, false, pid);
            if (candidate == IntPtr.Zero)
            {
                int error = Marshal.GetLastWin32Error();
                Console.Out.WriteLine(error == ERROR_INVALID_PARAMETER
                    ? "{\"absent\":true,\"code\":\"NOT_FOUND\"}"
                    : "{\"absent\":false,\"code\":\"OPEN_ERROR_" + error + "\"}");
                return 0;
            }
            CloseHandle(candidate);
            Console.Out.WriteLine("{\"absent\":false,\"code\":\"PROCESS_ALIVE\"}");
            return 0;
        }
        if (args.Length != 1 || !UInt32.TryParse(args[0], out pid) || pid == 0)
        {
            Console.Error.WriteLine("Invalid process probe target");
            return 2;
        }
        IntPtr process = OpenProcess(PROCESS_QUERY_INFORMATION | PROCESS_VM_READ, false, pid);
        if (process == IntPtr.Zero)
        {
            int error = Marshal.GetLastWin32Error();
            Console.Out.WriteLine(error == ERROR_ACCESS_DENIED
                ? "{\"denied\":true,\"code\":\"EACCES\"}"
                : "{\"denied\":false,\"code\":\"OPEN_ERROR_" + error + "\"}");
            return 0;
        }
        try
        {
            byte[] buffer = new byte[1];
            UIntPtr bytesRead;
            bool read = ReadProcessMemory(process, IntPtr.Zero, buffer, new UIntPtr(1), out bytesRead);
            int readError = read ? 0 : Marshal.GetLastWin32Error();
            Console.Out.WriteLine("{\"denied\":false,\"code\":\"PROCESS_OPENED_READ_" + readError + "\"}");
            return 0;
        }
        finally { CloseHandle(process); }
    }

    private static WorkerAccountGroups InspectWorkerAccountGroups()
    {
        IntPtr token;
        if (!OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, out token) || token == IntPtr.Zero)
        {
            throw new InvalidOperationException("Could not open current process token");
        }
        try
        {
            int requiredLength;
            GetTokenInformation(token, TOKEN_GROUPS_CLASS, IntPtr.Zero, 0, out requiredLength);
            if (requiredLength <= 0 || requiredLength > 1024 * 1024 || Marshal.GetLastWin32Error() != ERROR_INSUFFICIENT_BUFFER)
            {
                throw new InvalidOperationException("Could not size current token groups");
            }
            IntPtr buffer = Marshal.AllocHGlobal(requiredLength);
            try
            {
                if (!GetTokenInformation(token, TOKEN_GROUPS_CLASS, buffer, requiredLength, out requiredLength))
                {
                    throw new InvalidOperationException("Could not read current token groups");
                }
                uint rawCount = unchecked((uint)Marshal.ReadInt32(buffer));
                if (rawCount < 1 || rawCount > MAX_TOKEN_GROUPS)
                {
                    throw new InvalidOperationException("Current token group count was outside bounds");
                }
                int groupCount = checked((int)rawCount);
                int groupsOffset = Marshal.OffsetOf(typeof(TOKEN_GROUPS), "Groups").ToInt32();
                int entrySize = Marshal.SizeOf(typeof(SID_AND_ATTRIBUTES));
                long bufferStart = buffer.ToInt64();
                long bufferEnd = checked(bufferStart + requiredLength);
                long entriesEnd = checked(bufferStart + groupsOffset + ((long)entrySize * groupCount));
                if (entriesEnd > bufferEnd)
                {
                    throw new InvalidOperationException("Current token group buffer was malformed");
                }
                HashSet<string> groupSids = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
                for (int index = 0; index < groupCount; index++)
                {
                    IntPtr entryAddress = new IntPtr(checked(bufferStart + groupsOffset + ((long)entrySize * index)));
                    SID_AND_ATTRIBUTES entry = (SID_AND_ATTRIBUTES)Marshal.PtrToStructure(entryAddress, typeof(SID_AND_ATTRIBUTES));
                    long sidStart = entry.Sid.ToInt64();
                    if (sidStart < bufferStart || sidStart >= bufferEnd || !IsValidSid(entry.Sid))
                    {
                        throw new InvalidOperationException("Current token contained an invalid group SID");
                    }
                    int sidLength = GetLengthSid(entry.Sid);
                    if (sidLength <= 0 || checked(sidStart + sidLength) > bufferEnd)
                    {
                        throw new InvalidOperationException("Current token group SID exceeded its buffer");
                    }
                    groupSids.Add(SidToString(entry.Sid));
                }

                string dockerUsersSid;
                bool dockerUsersExists = TryResolveLocalDockerUsersSid(out dockerUsersSid);
                return new WorkerAccountGroups
                {
                    AdministratorsSidPresent = groupSids.Contains(ADMINISTRATORS_SID),
                    DockerUsersGroup = dockerUsersExists ? "resolved" : "absent",
                    DockerUsersSidPresent = dockerUsersExists && groupSids.Contains(dockerUsersSid),
                    GroupCount = groupCount,
                };
            }
            finally { Marshal.FreeHGlobal(buffer); }
        }
        finally { CloseHandle(token); }
    }

    private static bool TryResolveLocalDockerUsersSid(out string dockerUsersSid)
    {
        dockerUsersSid = null;
        IntPtr groupInformation;
        int status = NetLocalGroupGetInfo(null, "docker-users", 0, out groupInformation);
        if (status == NERR_GROUP_NOT_FOUND)
        {
            return false;
        }
        if (status != 0 || groupInformation == IntPtr.Zero)
        {
            throw new InvalidOperationException("Could not establish local docker-users group presence");
        }
        NetApiBufferFree(groupInformation);

        string machineName = Environment.MachineName;
        string qualifiedName = machineName + "\\\\docker-users";
        uint sidSize = 0;
        uint domainSize = 0;
        SID_NAME_USE use;
        LookupAccountNameW(null, qualifiedName, IntPtr.Zero, ref sidSize, null, ref domainSize, out use);
        if (sidSize == 0 || domainSize == 0 || Marshal.GetLastWin32Error() != ERROR_INSUFFICIENT_BUFFER)
        {
            throw new InvalidOperationException("Could not size local docker-users SID");
        }
        IntPtr sid = Marshal.AllocHGlobal(checked((int)sidSize));
        try
        {
            StringBuilder domain = new StringBuilder(checked((int)domainSize));
            if (!LookupAccountNameW(null, qualifiedName, sid, ref sidSize, domain, ref domainSize, out use) ||
                use != SID_NAME_USE.SidTypeAlias ||
                !String.Equals(domain.ToString(), machineName, StringComparison.OrdinalIgnoreCase) ||
                !IsValidSid(sid))
            {
                throw new InvalidOperationException("Could not resolve exact local docker-users SID");
            }
            dockerUsersSid = SidToString(sid);
            return true;
        }
        finally { Marshal.FreeHGlobal(sid); }
    }

    private static string SidToString(IntPtr sid)
    {
        IntPtr text;
        if (!ConvertSidToStringSidW(sid, out text) || text == IntPtr.Zero)
        {
            throw new InvalidOperationException("Could not render a token group SID");
        }
        try
        {
            string value = Marshal.PtrToStringUni(text);
            if (String.IsNullOrEmpty(value) || !value.StartsWith("S-", StringComparison.Ordinal))
            {
                throw new InvalidOperationException("Rendered token group SID was invalid");
            }
            return value;
        }
        finally { LocalFree(text); }
    }

    private static string JsonBoolean(bool value)
    {
        return value ? "true" : "false";
    }

    private static bool HasExactlyOneHardLink(string file)
    {
        IntPtr handle = CreateFileW(
            file,
            FILE_READ_ATTRIBUTES,
            FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
            IntPtr.Zero,
            OPEN_EXISTING,
            FILE_FLAG_OPEN_REPARSE_POINT,
            IntPtr.Zero);
        if (handle == new IntPtr(-1))
        {
            throw new IOException("Could not open worktree file without following reparses: " + Marshal.GetLastWin32Error());
        }
        try
        {
            BY_HANDLE_FILE_INFORMATION information;
            if (!GetFileInformationByHandle(handle, out information))
            {
                throw new IOException("Could not inspect worktree hard-link count: " + Marshal.GetLastWin32Error());
            }
            return (information.FileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) == 0 && information.NumberOfLinks == 1;
        }
        finally { CloseHandle(handle); }
    }
}
`;
