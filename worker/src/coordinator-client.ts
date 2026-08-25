import type {
  CodexAssignment,
  CoordinationMessage,
  CoordinationMessagePage,
  CoordinationContextSummary,
  JobAssignment,
  LeaseRenewal,
  RepositoryCredential,
  RepositoryCredentialPurpose,
  RepositoryAssignment,
  RunCompletion,
  RunEvent,
  RunLease,
  WorkerRegistration,
  WorkerRegistrationResponse,
} from "./types.js";

export class CoordinatorError extends Error {
  constructor(
    message: string,
    readonly status?: number,
    readonly retryAfterMs?: number,
  ) {
    super(message);
  }
}

export class LeaseLostError extends CoordinatorError {}

export class CoordinatorProtocolError extends CoordinatorError {}

const MINIMUM_REPOSITORY_CREDENTIAL_VALIDITY_MS = 60_000;
const DEFAULT_RESPONSE_MAXIMUM_BYTES = 256 * 1024;
// Matches WorkerProtocol.maximum_claim_response_bytes/0. The claim alone may
// contain a JSON-escaped 200,000-byte prompt plus 64 KiB of frozen context.
export const CLAIM_RESPONSE_MAXIMUM_BYTES = 1_536 * 1_024;

export type CoordinatorClientOptions = {
  baseUrl: URL;
  token: string;
  requestTimeoutMs: number;
  fetchImplementation?: typeof fetch;
};

export class CoordinatorClient {
  readonly #baseUrl: URL;
  readonly #token: string;
  readonly #requestTimeoutMs: number;
  readonly #fetch: typeof fetch;

  constructor(options: CoordinatorClientOptions) {
    this.#baseUrl = new URL(options.baseUrl);
    if (this.#baseUrl.username || this.#baseUrl.password || this.#baseUrl.search || this.#baseUrl.hash) {
      throw new CoordinatorError("Coordinator base URL must not contain credentials, a query, or a fragment");
    }
    if (!this.#baseUrl.pathname.endsWith("/")) {
      this.#baseUrl.pathname = `${this.#baseUrl.pathname}/`;
    }
    this.#token = options.token;
    this.#requestTimeoutMs = options.requestTimeoutMs;
    this.#fetch = options.fetchImplementation ?? fetch;
  }

  async register(registration: WorkerRegistration, signal?: AbortSignal): Promise<WorkerRegistrationResponse> {
    const value = await this.#jsonRequest("PUT", "api/v1/worker/registration", registration, signal);
    return registrationResponse(value);
  }

  async heartbeat(activeRunIds: string[], signal?: AbortSignal): Promise<void> {
    await this.#emptyRequest("POST", "api/v1/worker/heartbeat", { activeRunIds }, signal);
  }

  async claim(signal?: AbortSignal): Promise<RunLease | null> {
    const response = await this.#request("POST", "api/v1/worker/claims", {}, signal);
    if (response.status === 204) {
      return null;
    }

    return runLease(await this.#decodeJson(response, signal, CLAIM_RESPONSE_MAXIMUM_BYTES));
  }

  async renewLease(
    runId: string,
    leaseToken: string,
    fencingToken: number,
    signal?: AbortSignal,
  ): Promise<LeaseRenewal> {
    const response = await this.#jsonRequest(
      "POST",
      `api/v1/worker/runs/${encodeURIComponent(runId)}/heartbeat`,
      { leaseToken, fencingToken },
      signal,
    );
    return leaseRenewal(response);
  }

  async repositoryCredential(
    runId: string,
    leaseToken: string,
    fencingToken: number,
    purpose: RepositoryCredentialPurpose,
    signal?: AbortSignal,
  ): Promise<RepositoryCredential> {
    const response = await this.#jsonRequest(
      "POST",
      `api/v1/worker/runs/${encodeURIComponent(runId)}/repository-credentials`,
      { leaseToken, fencingToken, purpose },
      signal,
    );
    return repositoryCredentialResponse(response);
  }

  async appendEvent(
    runId: string,
    leaseToken: string,
    fencingToken: number,
    event: RunEvent,
    signal?: AbortSignal,
  ): Promise<void> {
    await this.#emptyRequest(
      "POST",
      `api/v1/worker/runs/${encodeURIComponent(runId)}/events`,
      { leaseToken, fencingToken, event },
      signal,
    );
  }

  async coordinationMessages(
    runId: string,
    leaseToken: string,
    fencingToken: number,
    afterMessageId?: string,
    signal?: AbortSignal,
  ): Promise<CoordinationMessagePage> {
    const response = await this.#jsonRequest(
      "POST",
      `api/v1/worker/runs/${encodeURIComponent(runId)}/messages/query`,
      { leaseToken, fencingToken, ...(afterMessageId ? { afterMessageId } : {}) },
      signal,
    );
    return coordinationMessagePage(response);
  }

  async createCoordinationMessage(
    runId: string,
    leaseToken: string,
    fencingToken: number,
    message: {
      clientMessageId: string;
      kind: "coordination" | "status" | "question" | "answer";
      recipient?: "operator" | "next-agent";
      body: string;
    },
    signal?: AbortSignal,
  ): Promise<string> {
    const response = object(
      await this.#jsonRequest(
        "POST",
        `api/v1/worker/runs/${encodeURIComponent(runId)}/messages`,
        { leaseToken, fencingToken, message },
        signal,
      ),
      "coordination message response",
    );
    return boundedString(response.messageId, "coordination message response.messageId", 1, 200);
  }

  async acknowledgeCoordinationMessages(
    runId: string,
    leaseToken: string,
    fencingToken: number,
    messageIds: string[],
    signal?: AbortSignal,
  ): Promise<void> {
    await this.#emptyRequest(
      "POST",
      `api/v1/worker/runs/${encodeURIComponent(runId)}/messages/acknowledge`,
      { leaseToken, fencingToken, messageIds },
      signal,
    );
  }

  async complete(
    runId: string,
    leaseToken: string,
    fencingToken: number,
    completion: RunCompletion,
    signal?: AbortSignal,
  ): Promise<void> {
    await this.#emptyRequest(
      "POST",
      `api/v1/worker/runs/${encodeURIComponent(runId)}/complete`,
      { leaseToken, fencingToken, completion },
      signal,
    );
  }

  async #emptyRequest(method: string, path: string, body: unknown, signal?: AbortSignal): Promise<void> {
    const response = await this.#request(method, path, body, signal);
    void response.body?.cancel().catch(() => undefined);
  }

  async #jsonRequest(method: string, path: string, body: unknown, signal?: AbortSignal): Promise<unknown> {
    return this.#decodeJson(await this.#request(method, path, body, signal), signal);
  }

  async #request(method: string, path: string, body: unknown, callerSignal?: AbortSignal): Promise<Response> {
    const requestAbort = requestSignal(callerSignal, this.#requestTimeoutMs);
    let response: Response;

    try {
      response = await this.#fetch(new URL(path.replace(/^\/+/, ""), this.#baseUrl), {
        method,
        signal: requestAbort.signal,
        redirect: "error",
        headers: {
          accept: "application/json",
          authorization: `Bearer ${this.#token}`,
          "content-type": "application/json",
          "user-agent": "local-symphony-worker/0.1.0",
        },
        body: JSON.stringify(body),
      });
    } catch (error) {
      if (callerSignal?.aborted) {
        throw callerSignal.reason instanceof Error ? callerSignal.reason : new CoordinatorError("Coordinator request canceled");
      }
      throw new CoordinatorError(`Coordinator request failed: ${safeErrorMessage(error)}`);
    } finally {
      requestAbort.dispose();
    }

    if (response.ok) {
      return response;
    }

    void response.body?.cancel().catch(() => undefined);
    const message = `Coordinator returned HTTP ${response.status}`;
    if (response.status === 409 || response.status === 410) {
      throw new LeaseLostError(message, response.status);
    }

    if (response.status === 429) {
      const retryAfterMs = retryAfterMilliseconds(response.headers.get("retry-after"));
      if (retryAfterMs === undefined) {
        throw new CoordinatorProtocolError("Coordinator returned an invalid Retry-After header", response.status);
      }
      throw new CoordinatorError(message, response.status, retryAfterMs);
    }

    throw new CoordinatorError(message, response.status);
  }

  async #decodeJson(
    response: Response,
    signal?: AbortSignal,
    maximumBytes = DEFAULT_RESPONSE_MAXIMUM_BYTES,
  ): Promise<unknown> {
    try {
      return JSON.parse(await boundedResponseText(response, signal, this.#requestTimeoutMs, maximumBytes));
    } catch (error) {
      if (error instanceof CoordinatorError) {
        throw error;
      }
      throw new CoordinatorProtocolError("Coordinator returned invalid JSON");
    }
  }
}

function registrationResponse(value: unknown): WorkerRegistrationResponse {
  const record = object(value, "registration response");
  return {
    workerId: boundedString(record.workerId, "workerId", 1, 200),
    heartbeatIntervalSeconds: boundedInteger(record.heartbeatIntervalSeconds, "heartbeatIntervalSeconds", 1, 3_600),
    leaseDurationSeconds: boundedInteger(record.leaseDurationSeconds, "leaseDurationSeconds", 5, 86_400),
  };
}

function runLease(value: unknown): RunLease {
  const record = object(value, "run lease");
  const duration = boundedInteger(record.leaseDurationMs, "leaseDurationMs", 5_000, 86_400_000);
  const renewAfter = boundedInteger(record.renewAfterMs, "renewAfterMs", 250, duration - 1);
  return {
    runId: boundedString(record.runId, "runId", 1, 200),
    leaseToken: boundedString(record.leaseToken, "leaseToken", 32, 512),
    fencingToken: boundedInteger(record.fencingToken, "fencingToken", 0, Number.MAX_SAFE_INTEGER),
    leaseExpiresAt: isoDate(record.leaseExpiresAt, "leaseExpiresAt"),
    leaseDurationMs: duration,
    renewAfterMs: renewAfter,
    job: jobAssignment(record.job),
  };
}

function leaseRenewal(value: unknown): LeaseRenewal {
  const record = object(value, "lease renewal");
  const duration = boundedInteger(record.leaseDurationMs, "leaseDurationMs", 5_000, 86_400_000);
  return {
    leaseExpiresAt: isoDate(record.leaseExpiresAt, "leaseExpiresAt"),
    leaseDurationMs: duration,
    renewAfterMs: boundedInteger(record.renewAfterMs, "renewAfterMs", 250, duration - 1),
  };
}

function repositoryCredentialResponse(value: unknown): RepositoryCredential {
  const record = object(value, "repository credential response");
  if (
    Object.keys(record).length !== 3 ||
    !Object.hasOwn(record, "username") ||
    !Object.hasOwn(record, "password") ||
    !Object.hasOwn(record, "expiresAt")
  ) {
    invalid("repository credential response");
  }
  const username = printableCredential(record.username, "repository credential username", 256);
  const password = printableCredential(record.password, "repository credential password", 4_096);
  const expiresAt = isoDate(record.expiresAt, "repository credential expiresAt");
  if (
    !/^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d{1,6})?Z$/u.test(expiresAt) ||
    Date.parse(expiresAt) - Date.now() < MINIMUM_REPOSITORY_CREDENTIAL_VALIDITY_MS
  ) {
    invalid("repository credential expiresAt");
  }
  return { username, password, expiresAt };
}

function jobAssignment(value: unknown): JobAssignment {
  const record = object(value, "job assignment");
  const assignment: JobAssignment = {
    id: boundedString(record.id, "job.id", 1, 200),
    prompt: boundedString(record.prompt, "job.prompt", 1, 200_000),
    workspaceKey: boundedString(record.workspaceKey, "job.workspaceKey", 1, 120),
    branch: boundedString(record.branch, "job.branch", 1, 240),
    repository: repositoryAssignment(record.repository),
    codex: codexAssignment(record.codex),
    coordinationMessages: coordinationMessages(record.coordinationMessages),
  };
  if (record.coordinationNextAfterMessageId !== undefined) {
    assignment.coordinationNextAfterMessageId = boundedString(
      record.coordinationNextAfterMessageId,
      "coordinationNextAfterMessageId",
      1,
      200,
    );
  }
  if (record.coordinationContext !== undefined) {
    assignment.coordinationContext = coordinationContextSummary(record.coordinationContext);
  }
  return assignment;
}

function coordinationContextSummary(value: unknown): CoordinationContextSummary {
  const record = object(value, "coordinationContext");
  const candidateCount = boundedInteger(
    record.candidateCount,
    "coordinationContext.candidateCount",
    0,
    Number.MAX_SAFE_INTEGER,
  );
  const selectedCount = boundedInteger(record.selectedCount, "coordinationContext.selectedCount", 0, 100);
  const omittedCount = boundedInteger(
    record.omittedCount,
    "coordinationContext.omittedCount",
    0,
    Number.MAX_SAFE_INTEGER,
  );
  const encodedBytes = boundedInteger(record.encodedBytes, "coordinationContext.encodedBytes", 2, 65_536);
  const truncated = booleanValue(record.truncated, "coordinationContext.truncated");
  const selection = boundedString(record.selection, "coordinationContext.selection", 1, 100);
  if (
    selection !== "newest-bounded-oldest-first-v1" ||
    selectedCount + omittedCount !== candidateCount ||
    truncated !== (omittedCount > 0)
  ) {
    invalid("coordinationContext");
  }
  return {
    candidateCount,
    selectedCount,
    omittedCount,
    encodedBytes,
    truncated,
    selection,
    snapshotAt: isoDate(record.snapshotAt, "coordinationContext.snapshotAt"),
  };
}

function coordinationMessagePage(value: unknown): CoordinationMessagePage {
  const record = object(value, "coordination message page");
  const page: CoordinationMessagePage = {
    messages: coordinationMessages(record.messages),
  };
  if (record.nextAfterMessageId !== undefined && record.nextAfterMessageId !== null) {
    page.nextAfterMessageId = boundedString(record.nextAfterMessageId, "nextAfterMessageId", 1, 200);
  }
  return page;
}

function coordinationMessages(value: unknown): CoordinationMessage[] {
  if (value === undefined) {
    return [];
  }
  if (!Array.isArray(value) || value.length > 100) {
    invalid("coordinationMessages");
  }

  return value.map((entry, index) => {
    const record = object(entry, `coordinationMessages[${index}]`);
    const kind = boundedString(record.kind, `coordinationMessages[${index}].kind`, 1, 20);
    if (!["coordination", "status", "question", "answer", "system"].includes(kind)) {
      invalid(`coordinationMessages[${index}].kind`);
    }
    return {
      id: boundedString(record.id, `coordinationMessages[${index}].id`, 1, 200),
      jobId: boundedString(record.jobId, `coordinationMessages[${index}].jobId`, 1, 200),
      sender: boundedString(record.sender, `coordinationMessages[${index}].sender`, 1, 200),
      kind: kind as CoordinationMessage["kind"],
      body: boundedString(record.body, `coordinationMessages[${index}].body`, 1, 8_000),
      payload: boundedJsonObject(record.payload, `coordinationMessages[${index}].payload`, 24_000),
      insertedAt: isoDate(record.insertedAt, `coordinationMessages[${index}].insertedAt`),
    };
  });
}

function boundedJsonObject(value: unknown, name: string, maximumBytes: number): Record<string, unknown> {
  const record = object(value, name);
  let encoded: string;
  try {
    encoded = JSON.stringify(record);
  } catch {
    invalid(name);
  }
  if (Buffer.byteLength(encoded, "utf8") > maximumBytes) {
    invalid(name);
  }
  return record;
}

function repositoryAssignment(value: unknown): RepositoryAssignment {
  const record = object(value, "repository assignment");
  const baseSha = boundedString(record.baseSha, "repository.baseSha", 40, 64);
  if (!/^(?:[a-f0-9]{40}|[a-f0-9]{64})$/i.test(baseSha)) {
    invalid("repository.baseSha");
  }
  return {
    cloneUrl: boundedString(record.cloneUrl, "repository.cloneUrl", 1, 2_000),
    defaultBranch: boundedString(record.defaultBranch, "repository.defaultBranch", 1, 240),
    baseSha,
  };
}

function codexAssignment(value: unknown): CodexAssignment {
  const record = object(value, "Codex assignment");
  const result: CodexAssignment = {
    networkAccess: booleanValue(record.networkAccess, "codex.networkAccess"),
  };
  if (record.model !== undefined) {
    result.model = boundedString(record.model, "codex.model", 1, 100);
  }
  if (record.threadId !== undefined) {
    result.threadId = boundedString(record.threadId, "codex.threadId", 1, 500);
  }
  if (record.reasoningEffort !== undefined) {
    const effort = boundedString(record.reasoningEffort, "codex.reasoningEffort", 1, 20);
    if (!["minimal", "low", "medium", "high", "xhigh", "max", "ultra"].includes(effort)) {
      invalid("codex.reasoningEffort");
    }
    result.reasoningEffort = effort as NonNullable<CodexAssignment["reasoningEffort"]>;
  }
  return result;
}

function object(value: unknown, name: string): Record<string, unknown> {
  if (typeof value !== "object" || value === null || Array.isArray(value)) {
    invalid(name);
  }
  return value as Record<string, unknown>;
}

function boundedString(value: unknown, name: string, minimum: number, maximum: number): string {
  if (typeof value !== "string" || value.length < minimum || value.length > maximum) {
    invalid(name);
  }
  return value;
}

function boundedInteger(value: unknown, name: string, minimum: number, maximum: number): number {
  if (!Number.isSafeInteger(value) || (value as number) < minimum || (value as number) > maximum) {
    invalid(name);
  }
  return value as number;
}

function booleanValue(value: unknown, name: string): boolean {
  if (typeof value !== "boolean") {
    invalid(name);
  }
  return value;
}

function printableCredential(value: unknown, name: string, maximum: number): string {
  if (typeof value !== "string" || value.length < 1 || value.length > maximum || !/^[\x21-\x7e]+$/u.test(value)) {
    invalid(name);
  }
  return value;
}

function isoDate(value: unknown, name: string): string {
  const text = boundedString(value, name, 20, 40);
  if (!Number.isFinite(Date.parse(text))) {
    invalid(name);
  }
  return text;
}

function invalid(field: string): never {
  throw new CoordinatorProtocolError(`Coordinator returned an invalid ${field}`);
}

function requestSignal(caller: AbortSignal | undefined, timeoutMs: number): {
  signal: AbortSignal;
  dispose: () => void;
} {
  const controller = new AbortController();
  const abortFromCaller = (): void => controller.abort(caller?.reason);
  if (caller?.aborted) {
    abortFromCaller();
  } else {
    caller?.addEventListener("abort", abortFromCaller, { once: true });
  }
  const timeout = setTimeout(() => controller.abort(new Error("Coordinator request timed out")), timeoutMs);
  timeout.unref();
  return {
    signal: controller.signal,
    dispose: () => {
      clearTimeout(timeout);
      caller?.removeEventListener("abort", abortFromCaller);
    },
  };
}

function safeErrorMessage(error: unknown): string {
  const message = error instanceof Error ? error.message : String(error);
  return message.replace(/[\r\n\t]+/g, " ").slice(0, 300);
}

function retryAfterMilliseconds(value: string | null): number | undefined {
  if (value === null || !/^[1-9]\d{0,3}$/u.test(value)) {
    return undefined;
  }
  const seconds = Number(value);
  return Number.isSafeInteger(seconds) && seconds <= 3_600 ? seconds * 1_000 : undefined;
}

async function boundedResponseText(
  response: Response,
  callerSignal: AbortSignal | undefined,
  timeoutMs: number,
  maximumBytes: number,
): Promise<string> {
  const contentLength = Number(response.headers.get("content-length"));
  if (Number.isFinite(contentLength) && contentLength > maximumBytes) {
    void response.body?.cancel().catch(() => undefined);
    throw new CoordinatorProtocolError("Coordinator response exceeded the size limit");
  }
  if (!response.body) {
    return "";
  }

  const reader = response.body.getReader();
  const decoder = new TextDecoder();
  const bodyAbort = new AbortController();
  const abortFromCaller = (): void => bodyAbort.abort(callerSignal?.reason);
  if (callerSignal?.aborted) {
    abortFromCaller();
  } else {
    callerSignal?.addEventListener("abort", abortFromCaller, { once: true });
  }
  const timeout = setTimeout(
    () => bodyAbort.abort(new CoordinatorError("Coordinator response body timed out")),
    timeoutMs,
  );
  timeout.unref();
  let rejectCanceled!: () => void;
  const bodyCanceled = new Promise<never>((_resolve, reject) => {
    rejectCanceled = (): void => {
      const reason = bodyAbort.signal.reason;
      reject(reason instanceof Error ? reason : new CoordinatorError("Coordinator response body canceled"));
    };
    if (bodyAbort.signal.aborted) {
      rejectCanceled();
    } else {
      bodyAbort.signal.addEventListener("abort", rejectCanceled, { once: true });
    }
  });
  let size = 0;
  let text = "";
  try {
    while (true) {
      const { done, value } = await Promise.race([reader.read(), bodyCanceled]);
      if (done) {
        return text + decoder.decode();
      }
      size += value.byteLength;
      if (size > maximumBytes) {
        throw new CoordinatorProtocolError("Coordinator response exceeded the size limit");
      }
      text += decoder.decode(value, { stream: true });
    }
  } catch (error) {
    await reader.cancel().catch(() => undefined);
    throw error;
  } finally {
    clearTimeout(timeout);
    callerSignal?.removeEventListener("abort", abortFromCaller);
    bodyAbort.signal.removeEventListener("abort", rejectCanceled);
  }
}
