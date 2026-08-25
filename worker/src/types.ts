export const RUN_EVENT_TYPES = [
  "thread_started",
  "turn_started",
  "item_started",
  "item_updated",
  "item_completed",
  "turn_completed",
  "turn_failed",
  "worker_error",
] as const;

export type RunEventType = (typeof RUN_EVENT_TYPES)[number];

export type WorkerRegistration = {
  protocolVersion: 1;
  name: string;
  platform: NodeJS.Platform;
  architecture: string;
  capabilities: string[];
  maxConcurrency: number;
  version: string;
};

export type WorkerRegistrationResponse = {
  workerId: string;
  heartbeatIntervalSeconds: number;
  leaseDurationSeconds: number;
};

export type RepositoryAssignment = {
  cloneUrl: string;
  defaultBranch: string;
  baseSha: string;
};

export type CodexAssignment = {
  model?: string;
  reasoningEffort?: "minimal" | "low" | "medium" | "high" | "xhigh" | "max" | "ultra";
  networkAccess: boolean;
  threadId?: string;
};

export type CoordinationMessage = {
  id: string;
  jobId: string;
  sender: string;
  kind: "coordination" | "status" | "question" | "answer" | "system";
  body: string;
  payload: Record<string, unknown>;
  insertedAt: string;
};

export type CoordinationContextSummary = {
  candidateCount: number;
  selectedCount: number;
  omittedCount: number;
  encodedBytes: number;
  truncated: boolean;
  selection: "newest-bounded-oldest-first-v1";
  snapshotAt: string;
};

export type JobAssignment = {
  id: string;
  prompt: string;
  workspaceKey: string;
  branch: string;
  repository: RepositoryAssignment;
  codex: CodexAssignment;
  coordinationMessages: CoordinationMessage[];
  coordinationContext?: CoordinationContextSummary;
  coordinationNextAfterMessageId?: string;
};

export type CoordinationMessagePage = {
  messages: CoordinationMessage[];
  nextAfterMessageId?: string;
};

export type RunLease = {
  runId: string;
  leaseToken: string;
  fencingToken: number;
  leaseExpiresAt: string;
  leaseDurationMs: number;
  renewAfterMs: number;
  job: JobAssignment;
};

export type LeaseRenewal = {
  leaseExpiresAt: string;
  leaseDurationMs: number;
  renewAfterMs: number;
};

export type RepositoryCredentialPurpose = "fetch" | "push";

export type RepositoryCredential = {
  username: string;
  password: string;
  expiresAt: string;
};

export type RunEvent = {
  sequence: number;
  type: RunEventType;
  occurredAt: string;
  payload: Record<string, unknown>;
};

export type RunCompletion = {
  status: "succeeded" | "failed" | "canceled";
  threadId?: string;
  headSha?: string;
  finalResponse?: string;
  error?: string;
  usage?: Record<string, number>;
};
