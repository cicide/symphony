import assert from "node:assert/strict";
import test from "node:test";

import {
  CLAIM_RESPONSE_MAXIMUM_BYTES,
  CoordinatorClient,
  CoordinatorError,
  CoordinatorProtocolError,
  LeaseLostError,
} from "../src/coordinator-client.js";

function claimResponse(prompt = "Implement the assigned change"): Record<string, unknown> {
  return {
    runId: "run-1",
    leaseToken: "x".repeat(32),
    fencingToken: 7,
    leaseExpiresAt: "2026-08-24T12:00:00Z",
    leaseDurationMs: 60_000,
    renewAfterMs: 20_000,
    job: {
      id: "job-1",
      prompt,
      workspaceKey: "routeplanner-job-1",
      branch: "codex/routeplanner-job-1",
      repository: {
        cloneUrl: "https://github.com/example/routeplanner.git",
        defaultBranch: "main",
        baseSha: "a".repeat(40),
      },
      codex: { networkAccess: false },
      coordinationMessages: [],
      coordinationContext: {
        candidateCount: 0,
        selectedCount: 0,
        omittedCount: 0,
        encodedBytes: 2,
        truncated: false,
        selection: "newest-bounded-oldest-first-v1",
        snapshotAt: "2026-08-24T12:00:00Z",
      },
    },
  };
}

test("authenticates registration without leaking the token into the body", async () => {
  const requests: Array<{ input: string; init?: RequestInit }> = [];
  const client = new CoordinatorClient({
    baseUrl: new URL("https://coordinator.example"),
    token: "top-secret",
    requestTimeoutMs: 1_000,
    fetchImplementation: async (input, init) => {
      requests.push({ input: input.toString(), ...(init ? { init } : {}) });
      return Response.json({ workerId: "worker-1", heartbeatIntervalSeconds: 15, leaseDurationSeconds: 60 });
    },
  });

  const response = await client.register({
    protocolVersion: 1,
    name: "worker",
    platform: "linux",
    architecture: "x64",
    capabilities: ["docker"],
    maxConcurrency: 1,
    version: "0.1.0",
  });

  assert.equal(response.workerId, "worker-1");
  assert.equal(requests[0]?.input, "https://coordinator.example/api/v1/worker/registration");
  assert.equal(new Headers(requests[0]?.init?.headers).get("authorization"), "Bearer top-secret");
  assert.doesNotMatch(String(requests[0]?.init?.body), /top-secret/);
});

test("maps a stale lease response to LeaseLostError", async () => {
  const client = new CoordinatorClient({
    baseUrl: new URL("https://coordinator.example"),
    token: "token",
    requestTimeoutMs: 1_000,
    fetchImplementation: async () => new Response("stale lease", { status: 409 }),
  });

  await assert.rejects(() => client.renewLease("run-1", "lease-1", 7), LeaseLostError);
});

test("preserves a coordinator base path and validates lease responses", async () => {
  const requests: string[] = [];
  const client = new CoordinatorClient({
    baseUrl: new URL("https://coordinator.example/symphony"),
    token: "token",
    requestTimeoutMs: 1_000,
    fetchImplementation: async (input) => {
      requests.push(input.toString());
      return Response.json({
        runId: "run-1",
        leaseToken: "x".repeat(32),
        fencingToken: 7,
        leaseExpiresAt: "2026-08-24T12:00:00Z",
        leaseDurationMs: 60_000,
        renewAfterMs: 20_000,
        job: {
          id: "job-1",
          prompt: "Implement the assigned change",
          workspaceKey: "routeplanner-job-1",
          branch: "codex/routeplanner-job-1",
          repository: {
            cloneUrl: "https://github.com/example/routeplanner.git",
            defaultBranch: "main",
            baseSha: "a".repeat(40),
          },
          codex: { networkAccess: false },
          coordinationContext: {
            candidateCount: 1_000_001,
            selectedCount: 0,
            omittedCount: 1_000_001,
            encodedBytes: 2,
            truncated: true,
            selection: "newest-bounded-oldest-first-v1",
            snapshotAt: "2026-08-24T12:00:00Z",
          },
        },
      });
    },
  });

  const lease = await client.claim();
  assert.equal(lease?.fencingToken, 7);
  assert.equal(lease?.renewAfterMs, 20_000);
  assert.equal(lease?.job.coordinationContext?.omittedCount, 1_000_001);
  assert.equal(requests[0], "https://coordinator.example/symphony/api/v1/worker/claims");
});

test("uses the endpoint-specific bounded claim response budget", async () => {
  const escapedPrompt = "\"".repeat(140_000);
  const validBody = JSON.stringify(claimResponse(escapedPrompt));
  assert.ok(Buffer.byteLength(validBody, "utf8") > 256 * 1024);
  assert.ok(Buffer.byteLength(validBody, "utf8") < CLAIM_RESPONSE_MAXIMUM_BYTES);

  const client = new CoordinatorClient({
    baseUrl: new URL("https://coordinator.example"),
    token: "worker-token-canary",
    requestTimeoutMs: 1_000,
    fetchImplementation: async () => new Response(validBody, {
      status: 200,
      headers: { "content-type": "application/json" },
    }),
  });

  assert.equal((await client.claim())?.job.prompt, escapedPrompt);

  const oversizedBody = JSON.stringify({
    ...claimResponse(),
    padding: "x".repeat(CLAIM_RESPONSE_MAXIMUM_BYTES),
  });
  const oversizedClient = new CoordinatorClient({
    baseUrl: new URL("https://coordinator.example"),
    token: "worker-token-canary",
    requestTimeoutMs: 1_000,
    fetchImplementation: async () => new Response(oversizedBody, {
      status: 200,
      headers: { "content-type": "application/json" },
    }),
  });

  await assert.rejects(() => oversizedClient.claim(), /response exceeded the size limit/);
});

test("keeps non-claim JSON responses at the 256 KiB ceiling", async () => {
  const client = new CoordinatorClient({
    baseUrl: new URL("https://coordinator.example"),
    token: "worker-token-canary",
    requestTimeoutMs: 1_000,
    fetchImplementation: async () => Response.json({
      workerId: "worker-1",
      heartbeatIntervalSeconds: 15,
      leaseDurationSeconds: 60,
      padding: "x".repeat(256 * 1024),
    }),
  });

  await assert.rejects(
    () => client.register({
      protocolVersion: 1,
      name: "worker",
      platform: "win32",
      architecture: "x64",
      capabilities: [],
      maxConcurrency: 1,
      version: "0.1.0",
    }),
    /response exceeded the size limit/,
  );
});

test("rejects ambiguous coordinator base URLs", () => {
  assert.throws(
    () => new CoordinatorClient({
      baseUrl: new URL("https://user:secret@coordinator.example/symphony?token=secret"),
      token: "token",
      requestTimeoutMs: 1_000,
    }),
    /must not contain credentials/,
  );
});

test("rejects malformed coordinator JSON before it reaches execution", async () => {
  const client = new CoordinatorClient({
    baseUrl: new URL("https://coordinator.example"),
    token: "token",
    requestTimeoutMs: 1_000,
    fetchImplementation: async () => Response.json({ runId: "run-1" }),
  });

  await assert.rejects(() => client.claim(), /invalid leaseDurationMs/);

  const nestedClient = new CoordinatorClient({
    baseUrl: new URL("https://coordinator.example"),
    token: "token",
    requestTimeoutMs: 1_000,
    fetchImplementation: async () => Response.json({
      runId: "run-1",
      leaseToken: "x".repeat(32),
      fencingToken: 1,
      leaseExpiresAt: "2026-08-24T12:00:00Z",
      leaseDurationMs: 60_000,
      renewAfterMs: 20_000,
      job: {
        id: "job-1",
        prompt: "Test",
        workspaceKey: "job-1",
        branch: "codex/job-1",
        repository: {
          cloneUrl: "https://github.com/example/repo.git",
          defaultBranch: "main",
          baseSha: "not-a-commit",
        },
        codex: { networkAccess: false },
      },
    }),
  });
  await assert.rejects(() => nestedClient.claim(), /invalid repository.baseSha/);
});

test("validates registration and renewal timing bounds", async () => {
  const responses = [
    { workerId: "worker-1", heartbeatIntervalSeconds: 0, leaseDurationSeconds: 60 },
    { leaseExpiresAt: "2026-08-24T12:00:00Z", leaseDurationMs: 5_000, renewAfterMs: 5_000 },
  ];
  const client = new CoordinatorClient({
    baseUrl: new URL("https://coordinator.example"),
    token: "token",
    requestTimeoutMs: 1_000,
    fetchImplementation: async () => Response.json(responses.shift()),
  });

  await assert.rejects(
    () => client.register({
      protocolVersion: 1,
      name: "worker",
      platform: "linux",
      architecture: "x64",
      capabilities: [],
      maxConcurrency: 1,
      version: "0.1.0",
    }),
    /invalid heartbeatIntervalSeconds/,
  );
  await assert.rejects(() => client.renewLease("run-1", "x".repeat(32), 1), /invalid renewAfterMs/);
});

test("requests a bounded unexpired repository credential without serializing it into the request", async () => {
  const passwordCanary = "github-password-canary-should-stay-in-response-memory";
  const requests: Array<{ url: string; body: string }> = [];
  const client = new CoordinatorClient({
    baseUrl: new URL("https://coordinator.example/symphony"),
    token: "worker-token",
    requestTimeoutMs: 1_000,
    fetchImplementation: async (input, init) => {
      requests.push({ url: input.toString(), body: String(init?.body) });
      return Response.json({
        username: "x-access-token",
        password: passwordCanary,
        expiresAt: new Date(Date.now() + 5 * 60_000).toISOString(),
      });
    },
  });

  const credential = await client.repositoryCredential("run-1", "l".repeat(32), 9, "fetch");
  assert.equal(credential.password, passwordCanary);
  assert.equal(
    requests[0]?.url,
    "https://coordinator.example/symphony/api/v1/worker/runs/run-1/repository-credentials",
  );
  assert.deepEqual(JSON.parse(requests[0]?.body ?? ""), {
    leaseToken: "l".repeat(32),
    fencingToken: 9,
    purpose: "fetch",
  });
  assert.doesNotMatch(requests[0]?.url ?? "", new RegExp(passwordCanary));
  assert.doesNotMatch(requests[0]?.body ?? "", new RegExp(passwordCanary));
});

test("queries, publishes, and acknowledges fenced coordination messages", async () => {
  const requests: Array<{ url: string; body: unknown }> = [];
  const messageId = "11111111-1111-4111-8111-111111111111";
  const nextId = "22222222-2222-4222-8222-222222222222";
  const clientMessageId = "33333333-3333-4333-8333-333333333333";
  const responses = [
    Response.json({
      messages: [{
        id: messageId,
        jobId: "job-1",
        sender: "operator",
        kind: "coordination",
        body: "Use the shared route contract.",
        payload: { contractCommit: "a".repeat(40) },
        insertedAt: "2026-08-24T12:00:00Z",
      }],
      nextAfterMessageId: nextId,
    }),
    Response.json({ messageId: clientMessageId }, { status: 201 }),
    new Response(null, { status: 204 }),
  ];
  const client = new CoordinatorClient({
    baseUrl: new URL("https://coordinator.example/symphony"),
    token: "worker-token",
    requestTimeoutMs: 1_000,
    fetchImplementation: async (input, init) => {
      requests.push({ url: input.toString(), body: JSON.parse(String(init?.body)) });
      return responses.shift() ?? new Response(null, { status: 500 });
    },
  });

  const page = await client.coordinationMessages("run-1", "l".repeat(32), 9, nextId);
  assert.equal(page.messages[0]?.id, messageId);
  assert.equal(page.nextAfterMessageId, nextId);

  const persistedId = await client.createCoordinationMessage(
    "run-1",
    "l".repeat(32),
    9,
    {
      clientMessageId,
      kind: "status",
      recipient: "next-agent",
      body: "The server-side contract is ready.",
    },
  );
  assert.equal(persistedId, clientMessageId);
  await client.acknowledgeCoordinationMessages("run-1", "l".repeat(32), 9, [messageId]);

  assert.deepEqual(requests.map((request) => request.url), [
    "https://coordinator.example/symphony/api/v1/worker/runs/run-1/messages/query",
    "https://coordinator.example/symphony/api/v1/worker/runs/run-1/messages",
    "https://coordinator.example/symphony/api/v1/worker/runs/run-1/messages/acknowledge",
  ]);
  assert.deepEqual(requests[0]?.body, {
    leaseToken: "l".repeat(32),
    fencingToken: 9,
    afterMessageId: nextId,
  });
  assert.deepEqual(requests[1]?.body, {
    leaseToken: "l".repeat(32),
    fencingToken: 9,
    message: {
      clientMessageId,
      kind: "status",
      recipient: "next-agent",
      body: "The server-side contract is ready.",
    },
  });
  assert.deepEqual(requests[2]?.body, {
    leaseToken: "l".repeat(32),
    fencingToken: 9,
    messageIds: [messageId],
  });
});

test("rejects malformed, expiring, or unparsable repository credentials without echoing secrets", async () => {
  const expiredClient = new CoordinatorClient({
    baseUrl: new URL("https://coordinator.example"),
    token: "worker-token",
    requestTimeoutMs: 1_000,
    fetchImplementation: async () => Response.json({
      username: "x-access-token",
      password: "github-password",
      expiresAt: new Date(Date.now() + 1_000).toISOString(),
    }),
  });
  await assert.rejects(
    () => expiredClient.repositoryCredential("run-1", "l".repeat(32), 9, "push"),
    CoordinatorProtocolError,
  );

  const extraFieldClient = new CoordinatorClient({
    baseUrl: new URL("https://coordinator.example"),
    token: "worker-token",
    requestTimeoutMs: 1_000,
    fetchImplementation: async () => Response.json({
      username: "x-access-token",
      password: "github-password",
      expiresAt: new Date(Date.now() + 5 * 60_000).toISOString(),
      debugToken: "must-not-be-accepted",
    }),
  });
  await assert.rejects(
    () => extraFieldClient.repositoryCredential("run-1", "l".repeat(32), 9, "fetch"),
    /invalid repository credential response/,
  );

  const malformedCanary = "malformed-json-password-canary";
  const malformedClient = new CoordinatorClient({
    baseUrl: new URL("https://coordinator.example"),
    token: "worker-token",
    requestTimeoutMs: 1_000,
    fetchImplementation: async () => new Response(
      `{"username":"x-access-token","password":"${malformedCanary}",`,
      { status: 200 },
    ),
  });
  await assert.rejects(
    () => malformedClient.repositoryCredential("run-1", "l".repeat(32), 9, "fetch"),
    (error: unknown) => {
      assert.ok(error instanceof CoordinatorProtocolError);
      assert.doesNotMatch(error.message, new RegExp(malformedCanary));
      return true;
    },
  );
});

test("parses a bounded Retry-After for credential throttling without reading the error body", async () => {
  const bodyCanary = "repository-credential-error-body-canary";
  const client = new CoordinatorClient({
    baseUrl: new URL("https://coordinator.example"),
    token: "worker-token",
    requestTimeoutMs: 1_000,
    fetchImplementation: async () => new Response(bodyCanary, {
      status: 429,
      headers: { "retry-after": "2" },
    }),
  });

  await assert.rejects(
    () => client.repositoryCredential("run-1", "l".repeat(32), 9, "fetch"),
    (error: unknown) => {
      assert.ok(error instanceof CoordinatorError);
      assert.ok(!(error instanceof CoordinatorProtocolError));
      assert.equal(error.status, 429);
      assert.equal(error.retryAfterMs, 2_000);
      assert.doesNotMatch(error.message, new RegExp(bodyCanary));
      return true;
    },
  );
});

test("rejects missing, ambiguous, or excessive Retry-After values", async () => {
  const bodyCanary = "invalid-retry-after-body-canary";
  const invalidValues: Array<string | undefined> = [
    undefined,
    "0",
    "01",
    "1, 2",
    "1.5",
    "Mon, 24 Aug 2026 12:00:00 GMT",
    "3601",
  ];

  for (const value of invalidValues) {
    const client = new CoordinatorClient({
      baseUrl: new URL("https://coordinator.example"),
      token: "worker-token",
      requestTimeoutMs: 1_000,
      fetchImplementation: async () => new Response(bodyCanary, {
        status: 429,
        ...(value === undefined ? {} : { headers: { "retry-after": value } }),
      }),
    });

    await assert.rejects(
      () => client.repositoryCredential("run-1", "l".repeat(32), 9, "push"),
      (error: unknown) => {
        assert.ok(error instanceof CoordinatorProtocolError);
        assert.equal(error.status, 429);
        assert.doesNotMatch(error.message, new RegExp(bodyCanary));
        return true;
      },
    );
  }
});

test("bounds successful response bodies by time as well as size", async () => {
  const body = new ReadableStream<Uint8Array>({
    start(controller) {
      controller.enqueue(new TextEncoder().encode('{"runId":"never-finishes"'));
    },
  });
  const client = new CoordinatorClient({
    baseUrl: new URL("https://coordinator.example"),
    token: "token",
    requestTimeoutMs: 25,
    fetchImplementation: async () => new Response(body, {
      status: 200,
      headers: { "content-type": "application/json" },
    }),
  });

  await assert.rejects(() => client.claim(), /response body timed out/);
});

test("cancels ignored success response bodies", async () => {
  let canceled = false;
  const client = new CoordinatorClient({
    baseUrl: new URL("https://coordinator.example"),
    token: "token",
    requestTimeoutMs: 1_000,
    fetchImplementation: async () => new Response(new ReadableStream({
      cancel() {
        canceled = true;
      },
    }), { status: 200 }),
  });

  await client.heartbeat([]);
  assert.equal(canceled, true);
});
