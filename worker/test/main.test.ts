import assert from "node:assert/strict";
import { mkdtemp, mkdir, readFile, rm } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import { performance } from "node:perf_hooks";
import test from "node:test";

import {
  CoordinatorError,
  CoordinatorProtocolError,
  LeaseLostError,
} from "../src/coordinator-client.js";
import {
  cancelActiveRuns,
  executeLease,
  prepareRuntimeDirectories,
  renewLeaseLoop,
  retryLeaseMutation,
  superviseRun,
} from "../src/main.js";
import type { ActiveRun, LeaseState } from "../src/main.js";
import type {
  LeaseCodexRunner,
  LeaseCoordinator,
  LeaseWorkspaceManager,
} from "../src/main.js";
import type { RunCompletion, RunLease } from "../src/types.js";
import { WorkspaceError } from "../src/workspace.js";
import { WorkerIsolationError } from "../src/isolation-error.js";

test("creates a fresh non-secret publication canary inside the dedicated Codex home", async () => {
  const root = await mkdtemp(path.join(os.tmpdir(), "symphony-worker-canary-"));
  const stateRoot = path.join(root, "state");
  const codexHome = path.join(root, "codex-home");
  await mkdir(codexHome, { recursive: true });

  try {
    const first = await prepareRuntimeDirectories(stateRoot, codexHome);
    const canaryPath = path.join(codexHome, ".symphony-publication-canary");
    assert.match(first, /^symphony-publication-canary-v1-[A-Za-z0-9_-]{40,100}$/u);
    assert.equal(await readFile(canaryPath, "utf8"), first);
    const second = await prepareRuntimeDirectories(stateRoot, codexHome);
    assert.notEqual(second, first);
    assert.equal(await readFile(canaryPath, "utf8"), second);
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});

test("supervises rejected run promises immediately and cancels every active run", async () => {
  const activeRuns = new Map<string, ActiveRun>();
  const controller = new AbortController();
  const failures: unknown[] = [];
  const active = superviseRun(
    "run-1",
    controller,
    async () => {
      throw new Error("run exploded");
    },
    activeRuns,
    (error) => failures.push(error),
  );

  assert.equal(activeRuns.get("run-1"), active);
  await active.promise;
  assert.equal(activeRuns.size, 0);
  assert.match(String(failures[0]), /run exploded/);

  const first = new AbortController();
  const second = new AbortController();
  const pending = new Promise<void>(() => undefined);
  activeRuns.set("run-2", { abortController: first, promise: pending });
  activeRuns.set("run-3", { abortController: second, promise: pending });
  const reason = new Error("test shutdown");
  cancelActiveRuns(activeRuns, reason);
  assert.equal(first.signal.reason, reason);
  assert.equal(second.signal.reason, reason);
});

test("downgrades an SDK success when publication cannot verify the remote branch", async () => {
  const credentialCanary = "github-publication-canary-not-in-completion";
  const credentialPurposes: string[] = [];
  let completion: RunCompletion | undefined;
  let released = false;
  const client: LeaseCoordinator = {
    acknowledgeCoordinationMessages: async () => {
      throw new Error("empty coordination context must not be acknowledged");
    },
    appendEvent: async () => undefined,
    coordinationMessages: async () => ({ messages: [] }),
    complete: async (_runId, _leaseToken, _fencingToken, value) => {
      completion = value;
    },
    renewLease: async () => ({
      leaseExpiresAt: new Date(Date.now() + 60_000).toISOString(),
      leaseDurationMs: 60_000,
      renewAfterMs: 20_000,
    }),
    repositoryCredential: async (_runId, _leaseToken, _fencingToken, purpose) => {
      credentialPurposes.push(purpose);
      return {
        username: "x-access-token",
        password: credentialCanary,
        expiresAt: new Date(Date.now() + 5 * 60_000).toISOString(),
      };
    },
  };
  const workspaceManager: LeaseWorkspaceManager = {
    prepare: async (job, provider, signal) => {
      await provider("fetch", signal);
      return {
        path: process.cwd(),
        jobId: job.id,
        workspaceKey: job.workspaceKey,
        branch: job.branch,
        repository: "example/repo",
        baseSha: job.repository.baseSha,
        gitConfigDigest: "digest",
        release: async () => { released = true; },
      };
    },
    finalize: async (_workspace, _job, provider, signal) => {
      await provider("push", signal);
      throw new WorkspaceError("Remote branch head could not be verified after push");
    },
  };
  const codexRunner: LeaseCodexRunner = {
    run: () => ({
      events: noEvents(),
      completion: Promise.resolve({ status: "succeeded" }),
      ensureQuiescent: async () => undefined,
    }),
  };

  await executeLease(client, workspaceManager, codexRunner, lease(), new AbortController());
  assert.equal(completion?.status, "failed");
  assert.equal(completion?.headSha, undefined);
  assert.deepEqual(credentialPurposes, ["fetch", "push"]);
  assert.ok(released);
  assert.doesNotMatch(JSON.stringify(completion), new RegExp(credentialCanary));
});

test("treats missing Codex descendant quiescence as worker-fatal before ack, push, completion, or release", async () => {
  const credentialPurposes: string[] = [];
  let acknowledged = false;
  let completed = false;
  let finalized = false;
  let released = false;
  const client: LeaseCoordinator = {
    acknowledgeCoordinationMessages: async () => { acknowledged = true; },
    appendEvent: async () => undefined,
    coordinationMessages: async () => ({ messages: [] }),
    complete: async () => { completed = true; },
    renewLease: async () => ({
      leaseExpiresAt: new Date(Date.now() + 60_000).toISOString(),
      leaseDurationMs: 60_000,
      renewAfterMs: 20_000,
    }),
    repositoryCredential: async (_runId, _leaseToken, _fencingToken, purpose) => {
      credentialPurposes.push(purpose);
      return {
        username: "x-access-token",
        password: "credential-never-sent-to-codex",
        expiresAt: new Date(Date.now() + 300_000).toISOString(),
      };
    },
  };
  const workspaceManager: LeaseWorkspaceManager = {
    prepare: async (job, provider, signal) => {
      await provider("fetch", signal);
      return {
        path: process.cwd(),
        jobId: job.id,
        workspaceKey: job.workspaceKey,
        branch: job.branch,
        repository: "example/repo",
        baseSha: job.repository.baseSha,
        gitConfigDigest: "digest",
        release: async () => { released = true; },
      };
    },
    finalize: async () => {
      finalized = true;
      return "b".repeat(40);
    },
  };
  const codexRunner: LeaseCodexRunner = {
    run: () => ({
      events: noEvents(),
      completion: Promise.resolve({ status: "succeeded" }),
      ensureQuiescent: async () => { throw new Error("attestation missing"); },
    }),
  };

  await assert.rejects(
    () => executeLease(client, workspaceManager, codexRunner, lease(), new AbortController()),
    WorkerIsolationError,
  );
  assert.deepEqual(credentialPurposes, ["fetch"]);
  assert.equal(acknowledged, false);
  assert.equal(finalized, false);
  assert.equal(completed, false);
  assert.equal(released, false);
});

test("hydrates every bounded coordination page before preparing the workspace", async () => {
  const firstMessage = {
    id: "11111111-1111-4111-8111-111111111111",
    jobId: "prerequisite-1",
    sender: "operator",
    kind: "coordination" as const,
    body: "First context message",
    payload: {},
    insertedAt: "2026-08-24T12:00:00Z",
  };
  const secondMessage = {
    id: "22222222-2222-4222-8222-222222222222",
    jobId: "prerequisite-1",
    sender: "worker:mac",
    kind: "status" as const,
    body: "Second context message",
    payload: { head_sha: "a".repeat(40) },
    insertedAt: "2026-08-24T12:00:01Z",
  };
  const thirdMessage = {
    id: "33333333-3333-4333-8333-333333333333",
    jobId: "prerequisite-1",
    sender: "worker:mac",
    kind: "answer" as const,
    body: "Final context message",
    payload: {},
    insertedAt: "2026-08-24T12:00:02Z",
  };
  const cursors: Array<string | undefined> = [];
  let acknowledgedMessageIds: string[] = [];
  let preparedBodies: string[] = [];
  let completion: RunCompletion | undefined;
  const client: LeaseCoordinator = {
    acknowledgeCoordinationMessages: async (_runId, _leaseToken, _fencingToken, messageIds) => {
      acknowledgedMessageIds = messageIds;
    },
    appendEvent: async () => undefined,
    complete: async (_runId, _leaseToken, _fencingToken, value) => { completion = value; },
    coordinationMessages: async (_runId, _leaseToken, _fencingToken, cursor) => {
      cursors.push(cursor);
      if (cursor === firstMessage.id) {
        return { messages: [secondMessage], nextAfterMessageId: secondMessage.id };
      }
      if (cursor === secondMessage.id) {
        return { messages: [thirdMessage] };
      }
      throw new Error("unexpected cursor");
    },
    renewLease: async () => ({
      leaseExpiresAt: new Date(Date.now() + 60_000).toISOString(),
      leaseDurationMs: 60_000,
      renewAfterMs: 20_000,
    }),
    repositoryCredential: async () => {
      throw new Error("credential should not be requested by this test");
    },
  };
  const workspaceManager: LeaseWorkspaceManager = {
    prepare: async (job) => {
      preparedBodies = job.coordinationMessages.map((message) => message.body);
      return {
        path: process.cwd(),
        jobId: job.id,
        workspaceKey: job.workspaceKey,
        branch: job.branch,
        repository: "example/repo",
        baseSha: job.repository.baseSha,
        gitConfigDigest: "digest",
        release: async () => undefined,
      };
    },
    finalize: async () => "b".repeat(40),
  };
  const codexRunner: LeaseCodexRunner = {
    run: () => ({
      events: noEvents(),
      completion: Promise.resolve({ status: "succeeded" }),
      ensureQuiescent: async () => undefined,
    }),
  };
  const pagedLease = lease();
  pagedLease.job.coordinationMessages = [firstMessage];
  pagedLease.job.coordinationNextAfterMessageId = firstMessage.id;
  const completeContext = [firstMessage, secondMessage, thirdMessage];
  pagedLease.job.coordinationContext = {
    candidateCount: completeContext.length,
    selectedCount: completeContext.length,
    omittedCount: 0,
    encodedBytes: Buffer.byteLength(JSON.stringify(completeContext), "utf8"),
    truncated: false,
    selection: "newest-bounded-oldest-first-v1",
    snapshotAt: "2026-08-24T12:00:03Z",
  };

  await executeLease(client, workspaceManager, codexRunner, pagedLease, new AbortController());

  assert.deepEqual(cursors, [firstMessage.id, secondMessage.id]);
  assert.deepEqual(preparedBodies, [
    "First context message",
    "Second context message",
    "Final context message",
  ]);
  assert.deepEqual(acknowledgedMessageIds, [firstMessage.id, secondMessage.id, thirdMessage.id]);
  assert.equal(pagedLease.job.coordinationNextAfterMessageId, undefined);
  assert.equal(completion?.status, "succeeded");
});

test("rejects number-free coordination context whose encoded bytes disagree with the manifest", async () => {
  const mismatchedLease = lease();
  mismatchedLease.job.coordinationMessages = [{
    id: "11111111-1111-4111-8111-111111111111",
    jobId: "prerequisite-1",
    sender: "operator",
    kind: "coordination",
    body: "Bound context",
    payload: { state: "ready" },
    insertedAt: "2026-08-24T12:00:00Z",
  }];
  const actualBytes = Buffer.byteLength(JSON.stringify(mismatchedLease.job.coordinationMessages), "utf8");
  mismatchedLease.job.coordinationContext = {
    candidateCount: 1,
    selectedCount: 1,
    omittedCount: 0,
    encodedBytes: actualBytes + 1,
    truncated: false,
    selection: "newest-bounded-oldest-first-v1",
    snapshotAt: "2026-08-24T12:00:01Z",
  };

  let prepared = false;
  let completion: RunCompletion | undefined;
  const client: LeaseCoordinator = {
    acknowledgeCoordinationMessages: async () => undefined,
    appendEvent: async () => undefined,
    complete: async (_runId, _leaseToken, _fencingToken, value) => { completion = value; },
    coordinationMessages: async () => {
      throw new Error("an unpaged context must not issue another query");
    },
    renewLease: async () => ({
      leaseExpiresAt: new Date(Date.now() + 60_000).toISOString(),
      leaseDurationMs: 60_000,
      renewAfterMs: 20_000,
    }),
    repositoryCredential: async () => {
      throw new Error("credentials must not be requested for invalid context");
    },
  };
  const workspaceManager: LeaseWorkspaceManager = {
    prepare: async () => {
      prepared = true;
      throw new Error("workspace must not be prepared");
    },
    finalize: async () => "b".repeat(40),
  };
  const codexRunner: LeaseCodexRunner = {
    run: () => {
      throw new Error("Codex must not run");
    },
  };

  await executeLease(client, workspaceManager, codexRunner, mismatchedLease, new AbortController());

  assert.equal(prepared, false);
  assert.equal(completion?.status, "failed");
  assert.match(completion?.error ?? "", /inconsistent encoded bytes/u);
});

test("rejects an oversized initial coordination page even when it has no cursor", async () => {
  let prepared = false;
  let acknowledged = false;
  let completion: RunCompletion | undefined;
  const oversizedLease = lease();
  oversizedLease.job.coordinationMessages = Array.from({ length: 100 }, (_value, index) => ({
    id: `${String(index).padStart(8, "0")}-1111-4111-8111-111111111111`,
    jobId: "prerequisite-oversized",
    sender: "operator",
    kind: "coordination" as const,
    body: `Message ${index} ${"界".repeat(300)}`,
    payload: {},
    insertedAt: "2026-08-24T12:00:00Z",
  }));
  assert.ok(Buffer.byteLength(JSON.stringify(oversizedLease.job.coordinationMessages), "utf8") > 65_536);

  const client: LeaseCoordinator = {
    acknowledgeCoordinationMessages: async () => { acknowledged = true; },
    appendEvent: async () => undefined,
    complete: async (_runId, _leaseToken, _fencingToken, value) => { completion = value; },
    coordinationMessages: async () => {
      throw new Error("an initial page without a cursor must not be queried again");
    },
    renewLease: async () => ({
      leaseExpiresAt: new Date(Date.now() + 60_000).toISOString(),
      leaseDurationMs: 60_000,
      renewAfterMs: 20_000,
    }),
    repositoryCredential: async () => {
      throw new Error("credentials must not be requested for an invalid assignment");
    },
  };
  const workspaceManager: LeaseWorkspaceManager = {
    prepare: async () => {
      prepared = true;
      throw new Error("workspace must not be prepared");
    },
    finalize: async () => "b".repeat(40),
  };
  const codexRunner: LeaseCodexRunner = {
    run: () => {
      throw new Error("Codex must not run");
    },
  };

  await executeLease(client, workspaceManager, codexRunner, oversizedLease, new AbortController());

  assert.equal(prepared, false);
  assert.equal(acknowledged, false);
  assert.equal(completion?.status, "failed");
  assert.match(completion?.error ?? "", /bounded worker limit/u);
});

test("renews serially with relative timing and retries transient coordinator failures", async () => {
  const stop = new AbortController();
  const state: LeaseState = {
    localDeadlineMs: performance.now() + 2_000,
    renewAfterMs: 1,
  };
  let calls = 0;
  let concurrent = 0;
  let maximumConcurrent = 0;
  const lost: LeaseLostError[] = [];
  const client = {
    renewLease: async () => {
      calls += 1;
      concurrent += 1;
      maximumConcurrent = Math.max(maximumConcurrent, concurrent);
      await wait(5);
      concurrent -= 1;
      if (calls === 1) {
        throw new CoordinatorError("temporary outage", 503);
      }
      setTimeout(() => stop.abort(), 0);
      return {
        leaseExpiresAt: "2026-08-24T12:00:00Z",
        leaseDurationMs: 750,
        renewAfterMs: 25,
      };
    },
  };

  await renewLeaseLoop(client, lease(), state, stop.signal, (error) => lost.push(error));
  assert.equal(calls, 2);
  assert.equal(maximumConcurrent, 1);
  assert.equal(lost.length, 0);
  assert.equal(state.renewAfterMs, 25);
  assert.ok(state.localDeadlineMs > performance.now());
});

test("distinguishes explicit lease loss and deadline cancellation from transient mutation errors", async () => {
  const explicitLoss = new LeaseLostError("revoked", 409);
  const stop = new AbortController();
  const lost: LeaseLostError[] = [];
  await renewLeaseLoop(
    { renewLease: async () => { throw explicitLoss; } },
    lease(),
    { localDeadlineMs: performance.now() + 1_000, renewAfterMs: 1 },
    stop.signal,
    (error) => lost.push(error),
  );
  assert.deepEqual(lost, [explicitLoss]);

  let attempts = 0;
  await retryLeaseMutation(
    async () => {
      attempts += 1;
      if (attempts === 1) {
        throw new CoordinatorError("retry me", 503);
      }
    },
    { localDeadlineMs: performance.now() + 2_000, renewAfterMs: 100 },
  );
  assert.equal(attempts, 2);

  let protocolAttempts = 0;
  await assert.rejects(
    () => retryLeaseMutation(
      async () => {
        protocolAttempts += 1;
        throw new CoordinatorProtocolError("invalid repository credential");
      },
      { localDeadlineMs: performance.now() + 1_000, renewAfterMs: 10 },
    ),
    CoordinatorProtocolError,
  );
  assert.equal(protocolAttempts, 1);

  const extendedState = { localDeadlineMs: performance.now() + 100, renewAfterMs: 1 };
  const renewalStop = new AbortController();
  const extended = retryLeaseMutation(
    (signal) => waitWithSignal(150, signal),
    extendedState,
    undefined,
    { maximumRetryMs: 500 },
  );
  const renew = renewLeaseLoop(
    {
      renewLease: async () => {
        setTimeout(() => renewalStop.abort(), 0);
        return {
          leaseExpiresAt: "2026-08-24T12:00:00Z",
          leaseDurationMs: 500,
          renewAfterMs: 100,
        };
      },
    },
    lease(),
    extendedState,
    renewalStop.signal,
    (error) => assert.fail(error.message),
  );
  await Promise.all([extended, renew]);

  await assert.rejects(
    () => retryLeaseMutation(
      async () => { throw new CoordinatorError("still unavailable", 503); },
      { localDeadlineMs: performance.now() + 1_000, renewAfterMs: 10 },
      undefined,
      { initialRetryDelayMs: 5, maximumRetryMs: 30 },
    ),
    (error: unknown) => {
      assert.ok(error instanceof CoordinatorError);
      assert.ok(!(error instanceof LeaseLostError));
      assert.match(error.message, /transient delivery retry budget/);
      return true;
    },
  );

  const deadlineState = { localDeadlineMs: performance.now() + 30, renewAfterMs: 10 };
  await assert.rejects(
    () => retryLeaseMutation(
      (signal) => new Promise<void>((_resolve, reject) => {
        const fail = (): void => reject(signal.reason);
        if (signal.aborted) {
          fail();
        } else {
          signal.addEventListener("abort", fail, { once: true });
        }
      }),
      deadlineState,
    ),
    LeaseLostError,
  );
});

test("honors credential throttling without hot-looping and never waits past the fenced lease", async () => {
  const attemptTimes: number[] = [];
  const result = await retryLeaseMutation(
    async () => {
      attemptTimes.push(performance.now());
      if (attemptTimes.length === 1) {
        throw new CoordinatorError("rate limited", 429, 60);
      }
      return "credential";
    },
    { localDeadlineMs: performance.now() + 1_000, renewAfterMs: 100 },
    undefined,
    { initialRetryDelayMs: 1, maximumRetryMs: 500 },
  );

  assert.equal(result, "credential");
  assert.equal(attemptTimes.length, 2);
  assert.ok((attemptTimes[1] ?? 0) - (attemptTimes[0] ?? 0) >= 45);

  let expiredLeaseAttempts = 0;
  const startedAt = performance.now();
  await assert.rejects(
    () => retryLeaseMutation(
      async () => {
        expiredLeaseAttempts += 1;
        throw new CoordinatorError("rate limited beyond lease", 429, 1_000);
      },
      { localDeadlineMs: performance.now() + 40, renewAfterMs: 10 },
      undefined,
      { initialRetryDelayMs: 1, maximumRetryMs: 2_000 },
    ),
    LeaseLostError,
  );
  assert.equal(expiredLeaseAttempts, 1);
  assert.ok(performance.now() - startedAt < 250);
});

test("does not retry forbidden or invalid repository credential requests", async () => {
  for (const status of [403, 422]) {
    let attempts = 0;
    await assert.rejects(
      () => retryLeaseMutation(
        async () => {
          attempts += 1;
          throw new CoordinatorError("repository credential denied", status);
        },
        { localDeadlineMs: performance.now() + 1_000, renewAfterMs: 100 },
        undefined,
        { initialRetryDelayMs: 1, maximumRetryMs: 100 },
      ),
      (error: unknown) => error instanceof CoordinatorError && error.status === status,
    );
    assert.equal(attempts, 1);
  }
});

function lease(): RunLease {
  return {
    runId: "run-lease-test",
    leaseToken: "x".repeat(32),
    fencingToken: 9,
    leaseExpiresAt: "2026-08-24T12:00:00Z",
    leaseDurationMs: 1_000,
    renewAfterMs: 1,
    job: {
      id: "job-lease-test",
      prompt: "Test",
      workspaceKey: "job-lease-test",
      branch: "codex/job-lease-test",
      repository: {
        cloneUrl: "https://github.com/example/repo.git",
        defaultBranch: "main",
        baseSha: "a".repeat(40),
      },
      codex: { networkAccess: false },
      coordinationMessages: [],
    },
  };
}

function wait(milliseconds: number): Promise<void> {
  return new Promise((resolve) => setTimeout(resolve, milliseconds));
}

function waitWithSignal(milliseconds: number, signal: AbortSignal): Promise<void> {
  return new Promise((resolve, reject) => {
    const timer = setTimeout(() => {
      signal.removeEventListener("abort", canceled);
      resolve();
    }, milliseconds);
    const canceled = (): void => {
      clearTimeout(timer);
      reject(signal.reason);
    };
    if (signal.aborted) {
      canceled();
    } else {
      signal.addEventListener("abort", canceled, { once: true });
    }
  });
}

async function* noEvents() {
  // A successful SDK run may legitimately have no projected progress events.
}
