import { randomBytes, randomUUID } from "node:crypto";
import { mkdir, open, realpath, rename, stat, unlink } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import { performance } from "node:perf_hooks";
import { pathToFileURL } from "node:url";

import { CodexRunner, codexEnvironment } from "./codex-runner.js";
import { loadConfig } from "./config.js";
import {
  CoordinatorClient,
  CoordinatorError,
  CoordinatorProtocolError,
  LeaseLostError,
} from "./coordinator-client.js";
import type { JobAssignment, RunCompletion, RunLease } from "./types.js";
import { WorkspaceManager } from "./workspace.js";
import type { RepositoryCredentialProvider } from "./workspace.js";
import { WorkerIsolationError } from "./isolation-error.js";
import {
  assertSensitivePipeInventoryUnchanged,
  attestWindowsSandbox,
} from "./sandbox-attestation.js";
import {
  assertEmptyCodexUserConfig,
  assertWorkerRootsUnchanged,
  canonicalizeWorkerRoots,
  createPermissionProfile,
} from "./sandbox-policy.js";
import { disposeWindowsSupervisor, prepareWindowsSupervisor } from "./windows-supervisor.js";
import { assertTrustedCodexEnvironmentUnchanged } from "./trusted-environment.js";

const WORKER_VERSION = "0.1.0";
const MAX_RETRY_DELAY_MS = 5_000;
const MAX_MUTATION_RETRY_MS = 30_000;
const CANCELED_COMPLETION_GRACE_MS = 2_000;
const SHUTDOWN_GRACE_MS = 30_000;
const PUBLICATION_CANARY_FILE = ".symphony-publication-canary";

export type ActiveRun = {
  abortController: AbortController;
  promise: Promise<void>;
};

export type LeaseState = {
  localDeadlineMs: number;
  renewAfterMs: number;
};

export type LeaseMutationRetryOptions = {
  initialRetryDelayMs?: number;
  maximumRetryMs?: number;
};

type RenewalClient = Pick<CoordinatorClient, "renewLease">;

export type LeaseCoordinator = Pick<
  CoordinatorClient,
  | "acknowledgeCoordinationMessages"
  | "appendEvent"
  | "complete"
  | "coordinationMessages"
  | "renewLease"
  | "repositoryCredential"
>;

export type LeaseWorkspaceManager = Pick<WorkspaceManager, "finalize" | "prepare">;

export type LeaseCodexRunner = Pick<CodexRunner, "run">;

const leaseDeadlineListeners = new WeakMap<LeaseState, Set<() => void>>();

export async function main(): Promise<void> {
  const config = loadConfig();
  await mkdir(config.stateRoot, { recursive: true, mode: 0o700 });
  await mkdir(config.workspaceRoot, { recursive: true, mode: 0o700 });
  const roots = await canonicalizeWorkerRoots({
    codexHome: config.codexHome,
    stateRoot: config.stateRoot,
    workspaceRoot: config.workspaceRoot,
    interactiveCodexHome: path.join(os.homedir(), ".codex"),
  });
  const publicationCanary = await prepareRuntimeDirectories(roots.stateRoot, roots.codexHome);
  await assertEmptyCodexUserConfig(roots.codexHome);
  const trustedEnvironment = await codexEnvironment(process.env, {
    codexHome: roots.codexHome,
    stateRoot: roots.stateRoot,
    workspaceRoot: roots.workspaceRoot,
  });
  const environment = trustedEnvironment.environment;
  const permissionProfile = createPermissionProfile({
    codexHome: roots.codexHome,
    environment,
    networkAccess: false,
    stateRoot: roots.stateRoot,
    workspaceRoot: roots.workspaceRoot,
  });
  const supervisor = await prepareWindowsSupervisor(roots.stateRoot, config.jobLimits, environment);
  let sandboxAttestation;
  try {
    sandboxAttestation = await attestWindowsSandbox({
      codexHome: roots.codexHome,
      environment,
      permissionProfile,
      runtime: supervisor,
      stateRoot: roots.stateRoot,
      trustedGitExecutable: trustedEnvironment.trustedGitExecutable,
      trustedGitVersion: trustedEnvironment.trustedGitVersion,
      workspaceRoot: roots.workspaceRoot,
    });
  } catch (error) {
    await disposeWindowsSupervisor(supervisor).catch(() => undefined);
    throw error;
  }
  const client = new CoordinatorClient({
    baseUrl: config.coordinatorUrl,
    token: config.workerToken,
    requestTimeoutMs: config.requestTimeoutMs,
  });
  const workspaceManager = new WorkspaceManager({
    root: roots.workspaceRoot,
    allowedRepositories: config.allowedRepositories,
    stateRoot: roots.stateRoot,
    publicationCanary,
    environment,
    gitExecutable: trustedEnvironment.trustedGitExecutable,
    reparseProbeExecutable: supervisor.probePath,
  });
  const codexRunner = new CodexRunner({
    environment,
    permissionProfile,
    supervisor,
    validateLaunchBoundary: async () => {
      await assertWorkerRootsUnchanged(roots);
      await assertEmptyCodexUserConfig(roots.codexHome);
      await assertTrustedCodexEnvironmentUnchanged(trustedEnvironment);
      await assertSensitivePipeInventoryUnchanged(sandboxAttestation);
      const currentSandboxAttestation = await attestWindowsSandbox({
        codexHome: roots.codexHome,
        environment,
        permissionProfile,
        runtime: supervisor,
        stateRoot: roots.stateRoot,
        trustedGitExecutable: trustedEnvironment.trustedGitExecutable,
        trustedGitVersion: trustedEnvironment.trustedGitVersion,
        workspaceRoot: roots.workspaceRoot,
      });
      await assertSensitivePipeInventoryUnchanged(currentSandboxAttestation);
    },
  });
  const stopController = new AbortController();
  const activeRuns = new Map<string, ActiveRun>();
  let stopping = false;
  let nextWorkerHeartbeatMs = 0;

  const stop = (): void => {
    if (stopping) {
      return;
    }
    stopping = true;
    const reason = new Error("Worker is shutting down");
    stopController.abort(reason);
    cancelActiveRuns(activeRuns, reason);
  };
  process.once("SIGINT", stop);
  process.once("SIGTERM", stop);

  const registration = await retryCoordinator(
    () => client.register({
      protocolVersion: 1,
      name: config.workerName,
      platform: process.platform,
      architecture: process.arch,
      capabilities: config.capabilities,
      maxConcurrency: config.maxConcurrency,
      version: WORKER_VERSION,
    }, stopController.signal),
    stopController.signal,
    "registration",
  ).catch((error: unknown) => {
    if (stopping) {
      return null;
    }
    throw error;
  });
  if (!registration) {
    return;
  }

  process.stdout.write(
    `Registered Symphony worker ${safeLogValue(registration.workerId)} as ${safeLogValue(config.workerName)}\n`,
  );

  while (!stopping) {
    if (performance.now() >= nextWorkerHeartbeatMs) {
      try {
        await client.heartbeat([...activeRuns.keys()], stopController.signal);
        nextWorkerHeartbeatMs = performance.now() + registration.heartbeatIntervalSeconds * 1_000;
      } catch (error) {
        if (!stopping) {
          logCoordinatorFailure("heartbeat", error);
          nextWorkerHeartbeatMs = performance.now() + Math.min(config.pollIntervalMs, 2_000);
        }
      }
    }

    while (!stopping && activeRuns.size < config.maxConcurrency) {
      let lease: RunLease | null;
      try {
        lease = await client.claim(stopController.signal);
      } catch (error) {
        if (!stopping) {
          logCoordinatorFailure("claim", error);
        }
        break;
      }
      if (!lease) {
        break;
      }
      if (stopping || stopController.signal.aborted) {
        break;
      }

      if (activeRuns.has(lease.runId)) {
        process.stderr.write(`Coordinator returned duplicate active run ${safeLogValue(lease.runId)}; ignoring duplicate claim\n`);
        break;
      }

      const abortController = new AbortController();
      superviseRun(
        lease.runId,
        abortController,
        () => executeLease(client, workspaceManager, codexRunner, lease, abortController),
        activeRuns,
        (error: unknown) => {
          process.stderr.write(`Run ${safeLogValue(lease.runId)} failed in worker supervision: ${safeError(error)}\n`);
          if (error instanceof WorkerIsolationError) {
            process.exitCode = 1;
            stop();
          }
        },
      );
    }

    try {
      await delay(config.pollIntervalMs, stopController.signal);
    } catch {
      // Signal-driven shutdown is handled below.
    }
  }

  await Promise.race([
    Promise.allSettled([...activeRuns.values()].map((active) => active.promise)),
    delay(SHUTDOWN_GRACE_MS),
  ]);
  await disposeWindowsSupervisor(supervisor);
}

export async function executeLease(
  client: LeaseCoordinator,
  workspaceManager: LeaseWorkspaceManager,
  codexRunner: LeaseCodexRunner,
  lease: RunLease,
  abortController: AbortController,
): Promise<void> {
  const renewalStop = new AbortController();
  const leaseState: LeaseState = {
    localDeadlineMs: performance.now() + lease.leaseDurationMs,
    renewAfterMs: lease.renewAfterMs,
  };
  let leaseLost = false;
  const renewal = renewLeaseLoop(client, lease, leaseState, renewalStop.signal, (error) => {
    leaseLost = true;
    abortController.abort(error);
  }).catch((error: unknown) => {
    leaseLost = true;
    abortController.abort(error);
  });

  let completion: RunCompletion;
  let workspace: Awaited<ReturnType<WorkspaceManager["prepare"]>> | undefined;
  let ensureCodexQuiescent: (() => Promise<void>) | undefined;
  let codexQuiescenceChecked = false;
  let isolationFailure: WorkerIsolationError | undefined;
  const credentialProvider: RepositoryCredentialProvider = (purpose, signal) => retryLeaseMutation(
    (attemptSignal) => client.repositoryCredential(
      lease.runId,
      lease.leaseToken,
      lease.fencingToken,
      purpose,
      attemptSignal,
    ),
    leaseState,
    signal,
  );
  try {
    const coordinationMessageIds = await hydrateCoordinationContext(
      client,
      lease,
      leaseState,
      abortController.signal,
    );
    workspace = await workspaceManager.prepare(lease.job, credentialProvider, abortController.signal);
    const result = codexRunner.run(lease.job, workspace.path, abortController.signal);
    ensureCodexQuiescent = result.ensureQuiescent;
    for await (const event of result.events) {
      await retryLeaseMutation(
        (attemptSignal) => client.appendEvent(
          lease.runId,
          lease.leaseToken,
          lease.fencingToken,
          event,
          attemptSignal,
        ),
        leaseState,
        abortController.signal,
      );
    }
    completion = await result.completion;
    codexQuiescenceChecked = true;
    try {
      await result.ensureQuiescent();
    } catch (error) {
      throw error instanceof WorkerIsolationError
        ? error
        : new WorkerIsolationError("Codex cleanup attestation failed", { cause: error });
    }
    if (coordinationMessageIds.length > 0) {
      await retryLeaseMutation(
        (attemptSignal) => client.acknowledgeCoordinationMessages(
          lease.runId,
          lease.leaseToken,
          lease.fencingToken,
          coordinationMessageIds,
          attemptSignal,
        ),
        leaseState,
        abortController.signal,
      );
    }
    if (completion.status === "succeeded") {
      completion.headSha = await workspaceManager.finalize(
        workspace,
        lease.job,
        credentialProvider,
        abortController.signal,
      );
    }
  } catch (error) {
    if (error instanceof WorkerIsolationError) {
      isolationFailure = error;
    }
    if (error instanceof LeaseLostError || abortController.signal.reason instanceof LeaseLostError) {
      leaseLost = true;
    }
    completion = {
      status: abortController.signal.aborted ? "canceled" : "failed",
      error: safeError(error),
    };
  }

  if (ensureCodexQuiescent && !codexQuiescenceChecked) {
    codexQuiescenceChecked = true;
    try {
      await ensureCodexQuiescent();
    } catch (error) {
      isolationFailure = error instanceof WorkerIsolationError
        ? error
        : new WorkerIsolationError(
          "Codex cleanup could not be positively attested; manual handoff required",
          { cause: error },
        );
    }
  }

  if (isolationFailure) {
    renewalStop.abort();
    await renewal;
    throw isolationFailure;
  }

  try {
    if (!leaseLost) {
      try {
        const completionSignal = abortController.signal.aborted
          ? AbortSignal.timeout(CANCELED_COMPLETION_GRACE_MS)
          : undefined;
        await retryLeaseMutation(
          (attemptSignal) => client.complete(
            lease.runId,
            lease.leaseToken,
            lease.fencingToken,
            completion,
            attemptSignal,
          ),
          leaseState,
          completionSignal,
        );
      } catch (error) {
        if (!(error instanceof LeaseLostError)) {
          throw error;
        }
      }
    }
  } finally {
    renewalStop.abort();
    await renewal;
    await workspace?.release();
  }
}

async function hydrateCoordinationContext(
  client: LeaseCoordinator,
  lease: RunLease,
  leaseState: LeaseState,
  signal: AbortSignal,
): Promise<string[]> {
  const messages = [...lease.job.coordinationMessages];
  ensureBoundedCoordinationContext(messages);
  const messageIds = new Set(messages.map((message) => message.id));
  const cursors = new Set<string>();
  let cursor = lease.job.coordinationNextAfterMessageId;

  while (cursor) {
    if (cursors.has(cursor)) {
      throw new CoordinatorProtocolError("Coordinator repeated a coordination message cursor");
    }
    cursors.add(cursor);

    const page = await retryLeaseMutation(
      (attemptSignal) => client.coordinationMessages(
        lease.runId,
        lease.leaseToken,
        lease.fencingToken,
        cursor,
        attemptSignal,
      ),
      leaseState,
      signal,
    );

    for (const message of page.messages) {
      if (messageIds.has(message.id)) {
        throw new CoordinatorProtocolError("Coordinator repeated a coordination message");
      }
      messageIds.add(message.id);
      messages.push(message);
    }

    ensureBoundedCoordinationContext(messages);
    cursor = page.nextAfterMessageId;
  }

  if (
    lease.job.coordinationContext &&
    lease.job.coordinationContext.selectedCount !== messages.length
  ) {
    throw new CoordinatorProtocolError("Coordinator returned an incomplete coordination context manifest");
  }

  if (
    lease.job.coordinationContext &&
    coordinationContextHasNoNumbers(messages) &&
    lease.job.coordinationContext.encodedBytes !== encodedCoordinationContextBytes(messages)
  ) {
    throw new CoordinatorProtocolError("Coordinator returned coordination context with inconsistent encoded bytes");
  }

  lease.job.coordinationMessages = messages;
  delete lease.job.coordinationNextAfterMessageId;
  return messages.map((message) => message.id);
}

function ensureBoundedCoordinationContext(messages: JobAssignment["coordinationMessages"]): void {
  if (messages.length > 100 || encodedCoordinationContextBytes(messages) > 65_536) {
    throw new CoordinatorProtocolError("Coordination context exceeded the bounded worker limit");
  }
}

function encodedCoordinationContextBytes(messages: JobAssignment["coordinationMessages"]): number {
  return Buffer.byteLength(JSON.stringify(messages), "utf8");
}

// JSON numbers do not retain their original wire spelling after parsing (for
// example 1.0 becomes 1). Exact byte equality is therefore sound only for
// number-free projections. The authenticated server verifies the v2 digest for
// every page; the worker always enforces count, duplicate, and 64 KiB bounds.
function coordinationContextHasNoNumbers(messages: JobAssignment["coordinationMessages"]): boolean {
  return !containsJsonNumber(messages);
}

function containsJsonNumber(value: unknown): boolean {
  if (typeof value === "number") {
    return true;
  }
  if (Array.isArray(value)) {
    return value.some(containsJsonNumber);
  }
  if (value !== null && typeof value === "object") {
    return Object.values(value).some(containsJsonNumber);
  }
  return false;
}

export async function renewLeaseLoop(
  client: RenewalClient,
  lease: RunLease,
  state: LeaseState,
  stopSignal: AbortSignal,
  loseLease: (error: LeaseLostError) => void,
): Promise<void> {
  let retryDelayMs = 250;
  while (!stopSignal.aborted) {
    try {
      await delay(state.renewAfterMs, stopSignal);
    } catch {
      return;
    }
    if (stopSignal.aborted) {
      return;
    }

    while (!stopSignal.aborted) {
      const attempt = leaseDeadlineSignal(stopSignal, state.localDeadlineMs);
      try {
        const renewed = await client.renewLease(
          lease.runId,
          lease.leaseToken,
          lease.fencingToken,
          attempt.signal,
        );
        if (attempt.signal.aborted) {
          throw abortReason(attempt.signal, "Lease renewal exceeded its local safety deadline");
        }
        if (performance.now() >= state.localDeadlineMs) {
          throw new LeaseLostError("Lease renewal exceeded its local safety deadline");
        }
        updateLeaseDeadline(state, performance.now() + renewed.leaseDurationMs);
        state.renewAfterMs = renewed.renewAfterMs;
        retryDelayMs = 250;
        break;
      } catch (error) {
        if (stopSignal.aborted) {
          return;
        }
        if (error instanceof LeaseLostError) {
          loseLease(error);
          return;
        }
        const pauseMs = coordinatorRetryDelay(error, retryDelayMs);
        if (!retryableCoordinatorError(error) || performance.now() + pauseMs >= state.localDeadlineMs) {
          loseLease(new LeaseLostError("Lease could not be renewed before its local safety deadline"));
          return;
        }
        await delay(pauseMs, stopSignal).catch(() => undefined);
        retryDelayMs = Math.min(retryDelayMs * 2, MAX_RETRY_DELAY_MS);
      } finally {
        attempt.dispose();
      }
    }
  }
}

export async function retryLeaseMutation<T>(
  operation: (signal: AbortSignal) => Promise<T>,
  state: LeaseState,
  signal?: AbortSignal,
  options: LeaseMutationRetryOptions = {},
): Promise<T> {
  let retryDelayMs = options.initialRetryDelayMs ?? 250;
  const maximumRetryMs = options.maximumRetryMs ?? MAX_MUTATION_RETRY_MS;
  const startedAtMs = performance.now();
  const deliveryDeadlineMs = startedAtMs + maximumRetryMs;
  while (true) {
    if (signal?.aborted) {
      throw abortReason(signal, "Lease mutation canceled");
    }
    if (performance.now() >= state.localDeadlineMs) {
      throw new LeaseLostError("Lease mutation reached its local safety deadline");
    }
    if (performance.now() >= deliveryDeadlineMs) {
      throw new CoordinatorError("Lease mutation exhausted its transient delivery retry budget");
    }
    const attempt = leaseMutationSignal(signal, state, deliveryDeadlineMs);
    try {
      const result = await operation(attempt.signal);
      if (attempt.signal.aborted) {
        throw abortReason(attempt.signal, "Lease mutation canceled");
      }
      if (performance.now() >= state.localDeadlineMs) {
        throw new LeaseLostError("Lease mutation reached its local safety deadline");
      }
      if (performance.now() >= deliveryDeadlineMs) {
        throw new CoordinatorError("Lease mutation exhausted its transient delivery retry budget");
      }
      return result;
    } catch (error) {
      if (attempt.signal.aborted) {
        throw abortReason(attempt.signal, "Lease mutation canceled");
      }
      if (signal?.aborted) {
        throw abortReason(signal, "Lease mutation canceled");
      }
      if (error instanceof LeaseLostError || !retryableCoordinatorError(error)) {
        throw error;
      }
      const pauseMs = coordinatorRetryDelay(error, retryDelayMs);
      const now = performance.now();
      if (now + pauseMs >= state.localDeadlineMs) {
        throw new LeaseLostError("Lease mutation cannot retry before its local safety deadline");
      }
      if (now + pauseMs >= deliveryDeadlineMs) {
        throw new CoordinatorError("Lease mutation exhausted its transient delivery retry budget");
      }
      const pause = leaseMutationSignal(signal, state, deliveryDeadlineMs);
      try {
        await delay(pauseMs, pause.signal);
      } finally {
        pause.dispose();
      }
      retryDelayMs = Math.min(retryDelayMs * 2, MAX_RETRY_DELAY_MS);
    } finally {
      attempt.dispose();
    }
  }
}

export function superviseRun(
  runId: string,
  abortController: AbortController,
  operation: () => Promise<void>,
  activeRuns: Map<string, ActiveRun>,
  reportFailure: (error: unknown) => void,
): ActiveRun {
  if (activeRuns.has(runId)) {
    throw new Error(`Run ${safeLogValue(runId)} is already active`);
  }

  let promise!: Promise<void>;
  promise = Promise.resolve()
    .then(operation)
    .catch((error: unknown) => {
      try {
        reportFailure(error);
      } catch {
        // A reporting failure must not turn a supervised run into an unhandled rejection.
      }
    })
    .finally(() => {
      if (activeRuns.get(runId)?.promise === promise) {
        activeRuns.delete(runId);
      }
    });
  const active = { abortController, promise };
  activeRuns.set(runId, active);
  return active;
}

export function cancelActiveRuns(activeRuns: ReadonlyMap<string, ActiveRun>, reason: Error): void {
  for (const active of activeRuns.values()) {
    active.abortController.abort(reason);
  }
}

function leaseDeadlineSignal(parent: AbortSignal | undefined, localDeadlineMs: number): {
  signal: AbortSignal;
  dispose: () => void;
} {
  const controller = new AbortController();
  const abortFromParent = (): void => controller.abort(parent?.reason);
  if (parent?.aborted) {
    abortFromParent();
  } else {
    parent?.addEventListener("abort", abortFromParent, { once: true });
  }

  const remainingMs = localDeadlineMs - performance.now();
  const deadline = new LeaseLostError("Lease reached its local safety deadline");
  const timer = remainingMs <= 0
    ? undefined
    : setTimeout(() => controller.abort(deadline), remainingMs);
  timer?.unref();
  if (remainingMs <= 0 && !controller.signal.aborted) {
    controller.abort(deadline);
  }

  return {
    signal: controller.signal,
    dispose: () => {
      if (timer) {
        clearTimeout(timer);
      }
      parent?.removeEventListener("abort", abortFromParent);
    },
  };
}

function updateLeaseDeadline(state: LeaseState, localDeadlineMs: number): void {
  state.localDeadlineMs = localDeadlineMs;
  for (const listener of leaseDeadlineListeners.get(state) ?? []) {
    listener();
  }
}

function leaseMutationSignal(
  parent: AbortSignal | undefined,
  state: LeaseState,
  deliveryDeadlineMs: number,
): { signal: AbortSignal; dispose: () => void } {
  const controller = new AbortController();
  let timer: NodeJS.Timeout | undefined;
  const abortFromParent = (): void => controller.abort(parent?.reason);
  const schedule = (): void => {
    if (controller.signal.aborted) {
      return;
    }
    if (timer) {
      clearTimeout(timer);
    }
    const now = performance.now();
    if (now >= state.localDeadlineMs) {
      controller.abort(new LeaseLostError("Lease mutation reached its local safety deadline"));
      return;
    }
    if (now >= deliveryDeadlineMs) {
      controller.abort(new CoordinatorError("Lease mutation exhausted its transient delivery retry budget"));
      return;
    }
    timer = setTimeout(schedule, Math.min(state.localDeadlineMs, deliveryDeadlineMs) - now);
    timer.unref();
  };

  if (parent?.aborted) {
    abortFromParent();
  } else {
    parent?.addEventListener("abort", abortFromParent, { once: true });
  }
  let listeners = leaseDeadlineListeners.get(state);
  if (!listeners) {
    listeners = new Set();
    leaseDeadlineListeners.set(state, listeners);
  }
  listeners.add(schedule);
  schedule();

  return {
    signal: controller.signal,
    dispose: () => {
      if (timer) {
        clearTimeout(timer);
      }
      parent?.removeEventListener("abort", abortFromParent);
      const currentListeners = leaseDeadlineListeners.get(state);
      currentListeners?.delete(schedule);
      if (currentListeners?.size === 0) {
        leaseDeadlineListeners.delete(state);
      }
    },
  };
}

function abortReason(signal: AbortSignal, fallback: string): Error {
  return signal.reason instanceof Error ? signal.reason : new Error(fallback);
}

async function retryCoordinator<T>(
  operation: () => Promise<T>,
  signal: AbortSignal,
  label: string,
): Promise<T> {
  let retryDelayMs = 500;
  while (true) {
    try {
      return await operation();
    } catch (error) {
      if (signal.aborted || !retryableCoordinatorError(error)) {
        throw error;
      }
      logCoordinatorFailure(label, error);
      await delay(coordinatorRetryDelay(error, retryDelayMs), signal);
      retryDelayMs = Math.min(retryDelayMs * 2, 30_000);
    }
  }
}

function coordinatorRetryDelay(error: unknown, fallbackMs: number): number {
  if (error instanceof CoordinatorError && error.retryAfterMs !== undefined) {
    return Math.max(fallbackMs, error.retryAfterMs);
  }
  return fallbackMs;
}

function retryableCoordinatorError(error: unknown): boolean {
  return error instanceof CoordinatorError &&
    !(error instanceof LeaseLostError) &&
    !(error instanceof CoordinatorProtocolError) &&
    (error.status === undefined || error.status === 408 || error.status === 425 || error.status === 429 || error.status >= 500);
}

function delay(milliseconds: number, signal?: AbortSignal): Promise<void> {
  return new Promise((resolve, reject) => {
    if (signal?.aborted) {
      reject(signal.reason);
      return;
    }
    const finish = (): void => {
      signal?.removeEventListener("abort", abort);
      resolve();
    };
    const timer = setTimeout(finish, milliseconds);
    const abort = (): void => {
      clearTimeout(timer);
      signal?.removeEventListener("abort", abort);
      reject(signal?.reason);
    };
    signal?.addEventListener("abort", abort, { once: true });
  });
}

function logCoordinatorFailure(operation: string, error: unknown): void {
  process.stderr.write(`Coordinator ${operation} failed; will retry: ${safeError(error)}\n`);
}

function safeError(error: unknown): string {
  const message = error instanceof Error ? error.message : String(error);
  return safeLogValue(message)
    .replace(/((?:token|secret|password|credential|key))\s*[=:]\s*\S+/gi, "$1=[REDACTED]")
    .replace(/([?&](?:access_token|token|key|secret|password)=)[^&\s]+/gi, "$1[REDACTED]")
    .replace(/https?:\/\/[^/@\s]+:[^/@\s]+@/gi, "https://[REDACTED]@");
}

function safeLogValue(value: string): string {
  return value.replace(/[\r\n\t]+/g, " ").slice(0, 500);
}

export async function prepareRuntimeDirectories(stateRoot: string, codexHome: string): Promise<string> {
  await mkdir(path.join(stateRoot, "profile"), { recursive: true, mode: 0o700 });

  try {
    const codexHomeStat = await stat(codexHome);
    if (!codexHomeStat.isDirectory()) {
      throw new Error("SYMPHONY_CODEX_HOME is not a directory");
    }
  } catch (error) {
    if ((error as NodeJS.ErrnoException).code === "ENOENT") {
      throw new Error("SYMPHONY_CODEX_HOME does not exist; create and authenticate the dedicated worker profile first");
    }
    throw error;
  }

  const canonicalCodexHome = await realpath(codexHome);
  const canaryPath = path.resolve(canonicalCodexHome, PUBLICATION_CANARY_FILE);
  if (path.dirname(canaryPath) !== canonicalCodexHome) {
    throw new Error("Publication canary path resolves outside SYMPHONY_CODEX_HOME");
  }
  const publicationCanary = `symphony-publication-canary-v1-${randomBytes(32).toString("base64url")}`;
  const temporaryPath = path.resolve(
    canonicalCodexHome,
    `${PUBLICATION_CANARY_FILE}.${process.pid}.${randomUUID()}.tmp`,
  );
  if (path.dirname(temporaryPath) !== canonicalCodexHome) {
    throw new Error("Temporary publication canary path resolves outside SYMPHONY_CODEX_HOME");
  }

  let temporaryExists = false;
  try {
    const handle = await open(temporaryPath, "wx", 0o600);
    temporaryExists = true;
    try {
      await handle.writeFile(publicationCanary, { encoding: "utf8" });
      await handle.sync();
    } finally {
      await handle.close();
    }
    await rename(temporaryPath, canaryPath);
    temporaryExists = false;
  } finally {
    if (temporaryExists) {
      try {
        await unlink(temporaryPath);
      } catch (error) {
        if ((error as NodeJS.ErrnoException).code !== "ENOENT") {
          throw error;
        }
      }
    }
  }
  return publicationCanary;
}

const entrypoint = process.argv[1];
if (entrypoint && import.meta.url === pathToFileURL(path.resolve(entrypoint)).href) {
  main().catch((error: unknown) => {
    process.stderr.write(`Symphony worker failed: ${safeError(error)}\n`);
    process.exitCode = 1;
  });
}
