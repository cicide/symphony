import os from "node:os";
import path from "node:path";

export type WorkerConfig = {
  coordinatorUrl: URL;
  workerToken: string;
  workerName: string;
  workspaceRoot: string;
  stateRoot: string;
  codexHome: string;
  allowedRepositories: string[];
  capabilities: string[];
  maxConcurrency: number;
  pollIntervalMs: number;
  requestTimeoutMs: number;
  jobLimits: WorkerJobLimits;
};

export type WorkerJobLimits = {
  activeProcessLimit: number;
  cpuRatePercent: number;
  jobMemoryBytes: number;
  wallClockTimeoutMs: number;
};

export const DEFAULT_WORKER_JOB_LIMITS: Readonly<WorkerJobLimits> = Object.freeze({
  activeProcessLimit: 64,
  cpuRatePercent: 50,
  jobMemoryBytes: 8 * 1_024 * 1_024 * 1_024,
  wallClockTimeoutMs: 30 * 60 * 1_000,
});

export class ConfigError extends Error {}

export function loadConfig(env: NodeJS.ProcessEnv = process.env): WorkerConfig {
  const coordinatorUrl = parseCoordinatorUrl(required(env, "SYMPHONY_COORDINATOR_URL"));
  const workerToken = required(env, "SYMPHONY_WORKER_TOKEN");
  const workerName = nonBlank(env.SYMPHONY_WORKER_NAME) ?? os.hostname();
  const workspaceRoot = path.resolve(
    nonBlank(env.SYMPHONY_WORKSPACE_ROOT) ?? path.join(os.homedir(), "symphony-workspaces"),
  );
  const stateRoot = path.resolve(
    nonBlank(env.SYMPHONY_WORKER_STATE_ROOT) ?? path.join(os.homedir(), ".local-symphony-worker"),
  );
  const codexHome = dedicatedCodexHome(required(env, "SYMPHONY_CODEX_HOME"));
  assertIsolatedWorkspaceRoot(workspaceRoot, stateRoot, codexHome);
  rejectCustomCodexEnvironment(env.SYMPHONY_CODEX_ALLOWED_ENV);

  return {
    coordinatorUrl,
    workerToken,
    workerName,
    workspaceRoot,
    stateRoot,
    codexHome,
    allowedRepositories: parseRepositories(required(env, "SYMPHONY_ALLOWED_GITHUB_REPOSITORIES")),
    capabilities: parseCapabilities(env.SYMPHONY_WORKER_CAPABILITIES),
    maxConcurrency: singletonConcurrency(env.SYMPHONY_WORKER_MAX_CONCURRENCY),
    pollIntervalMs: positiveInteger(env.SYMPHONY_WORKER_POLL_INTERVAL_MS, 2_000),
    requestTimeoutMs: positiveInteger(env.SYMPHONY_WORKER_REQUEST_TIMEOUT_MS, 30_000),
    jobLimits: {
      activeProcessLimit: boundedInteger(
        env.SYMPHONY_WORKER_JOB_ACTIVE_PROCESS_LIMIT,
        DEFAULT_WORKER_JOB_LIMITS.activeProcessLimit,
        8,
        256,
        "SYMPHONY_WORKER_JOB_ACTIVE_PROCESS_LIMIT",
      ),
      cpuRatePercent: boundedInteger(
        env.SYMPHONY_WORKER_JOB_CPU_PERCENT,
        DEFAULT_WORKER_JOB_LIMITS.cpuRatePercent,
        10,
        80,
        "SYMPHONY_WORKER_JOB_CPU_PERCENT",
      ),
      jobMemoryBytes: boundedInteger(
        env.SYMPHONY_WORKER_JOB_MEMORY_MB,
        DEFAULT_WORKER_JOB_LIMITS.jobMemoryBytes / (1_024 * 1_024),
        128,
        32 * 1_024,
        "SYMPHONY_WORKER_JOB_MEMORY_MB",
      ) * 1_024 * 1_024,
      wallClockTimeoutMs: boundedInteger(
        env.SYMPHONY_WORKER_TURN_TIMEOUT_MS,
        DEFAULT_WORKER_JOB_LIMITS.wallClockTimeoutMs,
        1_000,
        2 * 60 * 60 * 1_000,
        "SYMPHONY_WORKER_TURN_TIMEOUT_MS",
      ),
    },
  };
}

function parseCoordinatorUrl(value: string): URL {
  let parsed: URL;

  try {
    parsed = new URL(value);
  } catch {
    throw new ConfigError("SYMPHONY_COORDINATOR_URL must be an absolute URL");
  }

  if (!['https:', 'http:'].includes(parsed.protocol)) {
    throw new ConfigError("SYMPHONY_COORDINATOR_URL must use http or https");
  }

  if (parsed.protocol === "http:" && !isLoopback(parsed.hostname)) {
    throw new ConfigError(
      "Plain HTTP is allowed only for a loopback coordinator; use HTTPS across the LAN or VPN",
    );
  }

  parsed.pathname = parsed.pathname.replace(/\/+$/, "");
  return parsed;
}

function required(env: NodeJS.ProcessEnv, name: string): string {
  const value = nonBlank(env[name]);
  if (value === undefined) {
    throw new ConfigError(`${name} is required`);
  }

  return value;
}

function nonBlank(value: string | undefined): string | undefined {
  const trimmed = value?.trim();
  return trimmed ? trimmed : undefined;
}

function parseCapabilities(value: string | undefined): string[] {
  const capabilities = [...new Set((value ?? "").split(",").map((item) => item.trim().toLowerCase()).filter(Boolean))]
    .sort();
  if (capabilities.length > 32 || capabilities.some((item) => !/^[a-z0-9][a-z0-9._-]{0,99}$/.test(item))) {
    throw new ConfigError(
      "SYMPHONY_WORKER_CAPABILITIES must contain at most 32 lowercase-compatible capability names",
    );
  }
  if (capabilities.includes("docker")) {
    throw new ConfigError(
      "Unattended v1 workers may not advertise docker; Docker Desktop named pipes are a host-administration boundary",
    );
  }
  return capabilities;
}

function parseRepositories(value: string): string[] {
  const repositories = [...new Set(value.split(",").map((item) => item.trim().toLowerCase()).filter(Boolean))].sort();
  if (repositories.length === 0 || repositories.some((item) => !/^[a-z0-9][a-z0-9_.-]*\/[a-z0-9][a-z0-9_.-]*$/i.test(item))) {
    throw new ConfigError("SYMPHONY_ALLOWED_GITHUB_REPOSITORIES must contain owner/repository entries");
  }
  return repositories;
}

function rejectCustomCodexEnvironment(value: string | undefined): void {
  if (value?.trim()) {
    throw new ConfigError(
      "SYMPHONY_CODEX_ALLOWED_ENV is unsupported for unattended workers; Codex receives only the fixed audited environment",
    );
  }
}

function dedicatedCodexHome(value: string): string {
  const resolved = path.resolve(value);
  const interactiveDefault = path.resolve(os.homedir(), ".codex");
  if (samePath(resolved, interactiveDefault)) {
    throw new ConfigError("SYMPHONY_CODEX_HOME must be a dedicated worker profile, not the interactive ~/.codex profile");
  }
  return resolved;
}

function samePath(left: string, right: string): boolean {
  return process.platform === "win32" ? left.toLowerCase() === right.toLowerCase() : left === right;
}

function assertIsolatedWorkspaceRoot(
  workspaceRoot: string,
  stateRoot: string,
  codexHome: string,
): void {
  if (pathsOverlap(workspaceRoot, stateRoot)) {
    throw new ConfigError(
      "SYMPHONY_WORKSPACE_ROOT and SYMPHONY_WORKER_STATE_ROOT must not be equal, ancestors, or descendants",
    );
  }
  if (pathsOverlap(workspaceRoot, codexHome)) {
    throw new ConfigError(
      "SYMPHONY_WORKSPACE_ROOT and SYMPHONY_CODEX_HOME must not be equal, ancestors, or descendants",
    );
  }
  if (pathsOverlap(stateRoot, codexHome)) {
    throw new ConfigError(
      "SYMPHONY_WORKER_STATE_ROOT and SYMPHONY_CODEX_HOME must not be equal, ancestors, or descendants",
    );
  }
}

function pathsOverlap(left: string, right: string): boolean {
  const normalizedLeft = comparablePath(left);
  const normalizedRight = comparablePath(right);
  if (normalizedLeft === normalizedRight) {
    return true;
  }
  const leftPrefix = normalizedLeft.endsWith(path.sep) ? normalizedLeft : `${normalizedLeft}${path.sep}`;
  const rightPrefix = normalizedRight.endsWith(path.sep) ? normalizedRight : `${normalizedRight}${path.sep}`;
  return normalizedLeft.startsWith(rightPrefix) || normalizedRight.startsWith(leftPrefix);
}

function comparablePath(value: string): string {
  const resolved = path.resolve(value);
  return process.platform === "win32" ? resolved.toLowerCase() : resolved;
}

function positiveInteger(value: string | undefined, fallback: number): number {
  if (value === undefined || value.trim() === "") {
    return fallback;
  }

  const parsed = Number(value);
  if (!Number.isSafeInteger(parsed) || parsed <= 0) {
    throw new ConfigError(`Expected a positive integer, received ${JSON.stringify(value)}`);
  }

  return parsed;
}

function singletonConcurrency(value: string | undefined): number {
  const parsed = value === undefined || value.trim() === "" ? 1 : Number(value);
  if (parsed !== 1) {
    throw new ConfigError(
      "SYMPHONY_WORKER_MAX_CONCURRENCY must be exactly 1 for unattended Windows v1 isolation",
    );
  }
  return 1;
}

function boundedInteger(
  value: string | undefined,
  fallback: number,
  minimum: number,
  maximum: number,
  name: string,
): number {
  const parsed = value === undefined || value.trim() === "" ? fallback : Number(value);
  if (!Number.isSafeInteger(parsed) || parsed < minimum || parsed > maximum) {
    throw new ConfigError(`${name} must be an integer from ${minimum} through ${maximum}`);
  }
  return parsed;
}

function isLoopback(hostname: string): boolean {
  const normalized = hostname.replace(/^\[|\]$/g, "").toLowerCase();
  return normalized === "localhost" || normalized === "127.0.0.1" || normalized === "::1";
}
