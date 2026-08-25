import { AsyncLocalStorage } from "node:async_hooks";
import { spawn } from "node:child_process";
import { createHash, randomUUID } from "node:crypto";
import { constants as fsConstants } from "node:fs";
import { lstat, mkdir, mkdtemp, open, readdir, realpath, rm, stat, unlink, writeFile } from "node:fs/promises";
import { hostname as operatingSystemHostname } from "node:os";
import path from "node:path";

import type {
  JobAssignment,
  RepositoryCredential,
  RepositoryCredentialPurpose,
} from "./types.js";

const SAFE_WORKSPACE_KEY = /^[a-zA-Z0-9][a-zA-Z0-9._-]{0,119}$/;
const SAFE_BRANCH = /^codex\/[a-zA-Z0-9][a-zA-Z0-9._\/-]{0,199}$/;
const WINDOWS_RESERVED_NAME = /^(?:con|prn|aux|nul|com[1-9]|lpt[1-9])(?:\..*)?$/i;
const DEFAULT_GIT_TIMEOUT_MS = 120_000;
const DEFAULT_OUTPUT_LIMIT_BYTES = 1024 * 1024;
const MINIMUM_GIT_CREDENTIAL_VALIDITY_MS = 30_000;
const WORKSPACE_LOCK_VERSION = 1;
const DEFAULT_WORKSPACE_LOCK_STALE_AFTER_MS = 5 * 60_000;
const MIN_WORKSPACE_LOCK_STALE_AFTER_MS = 30_000;
const MAX_WORKSPACE_LOCK_STALE_AFTER_MS = 24 * 60 * 60_000;
const MAX_WORKSPACE_LOCK_BYTES = 4096;
const MAX_STAGED_PATHS = 256;
const MAX_STAGED_PATH_BYTES = 4096;
const MAX_STAGED_PATH_LIST_BYTES = 256 * 1024;
const MAX_STAGED_DIFF_BYTES = 8 * 1024 * 1024;
const MAX_STAGED_ADDED_LINES = 250_000;
const STAGED_SCAN_TIMEOUT_MS = 30_000;
const WORKTREE_SCAN_TIMEOUT_MS = 30_000;
const MAX_WORKTREE_SCAN_ENTRIES = 200_000;
const MAX_WORKTREE_SCAN_DEPTH = 64;
const MAX_PUBLICATION_COMMITS = 256;
const MAX_PUBLICATION_COMMIT_LIST_BYTES = 128 * 1024;
const MAX_PUBLICATION_COMMIT_OBJECT_BYTES = 64 * 1024;
const MAX_PUBLICATION_COMMIT_METADATA_BYTES = 1024 * 1024;
const MAX_PUBLICATION_DIFF_METADATA_BYTES = 2 * MAX_STAGED_PATH_LIST_BYTES;
const WORKER_INSTANCE_ID = randomUUID();
const PROCESS_STARTED_AT = new Date(Date.now() - process.uptime() * 1000).toISOString();
const GIT_CREDENTIAL_USERNAME_ENV = "SYMPHONY_GIT_ASKPASS_USERNAME";
const GIT_CREDENTIAL_PASSWORD_ENV = "SYMPHONY_GIT_ASKPASS_PASSWORD";
const GIT_CREDENTIAL_REPOSITORY_ENV = "SYMPHONY_GIT_ASKPASS_REPOSITORY_URL";
const GITHUB_CREDENTIAL_USERNAME = "x-access-token";
const PRIVATE_KEY_MATERIAL =
  /-----BEGIN (?:[A-Z0-9]+ )*PRIVATE KEY-----|-----BEGIN PGP (?:PRIVATE KEY) BLOCK-----/iu;
const SYMPHONY_WORKER_CREDENTIAL =
  /(?:^|[^a-z0-9_-])symw_v1_[a-z0-9_-]{43,128}(?![a-z0-9_-])/iu;
const WELL_KNOWN_CREDENTIAL =
  /\b(?:github_pat_[a-z0-9_]{40,}|gh[pousr]_[a-z0-9]{36,}|sk-(?:proj-[a-z0-9_-]{48,}|[a-z0-9]{48})|xox[baprs]-[a-z0-9-]{20,}|(?:AKIA|ASIA)[0-9A-Z]{16})\b/iu;
const JWT_CREDENTIAL = /\beyJ[a-z0-9_-]{10,}\.[a-z0-9_-]{10,}\.[a-z0-9_-]{10,}\b/iu;
const CREDENTIAL_BEARING_URL =
  /\b[a-z][a-z0-9+.-]*:\/\/[^\s/@:]+:[^\s/@]+@[^\s<>'"]+|https:\/\/hooks\.slack\.com\/services\/[A-Z0-9/_-]{20,}/iu;
const SENSITIVE_URL_QUERY =
  /https?:\/\/[^\s<>'"]+[?&](?:access[_-]?token|api[_-]?key|client[_-]?secret|password|refresh[_-]?token|secret|signature|token)=[^&#\s<>'"]{20,}/iu;
const AUTHORIZATION_CREDENTIAL =
  /\bauthorization\b["']?\s*[:=]\s*["']?(?:basic|bearer)\s+[a-z0-9._~+/=-]{12,}/iu;
const LABELED_PROVIDER_CREDENTIAL =
  /\b(?:GITHUB_TOKEN|OPENAI_API_KEY|SLACK_(?:API|BOT|APP)_TOKEN|AWS_SECRET_ACCESS_KEY)\b\s*[:=]\s*["']?[a-z0-9_+./=-]{20,}/iu;
const ASKPASS_PROGRAM = `"use strict";
if (process.env.SYMPHONY_GIT_ASKPASS_MODE !== "1") process.exit(1);
const rawPrompt = String(process.argv[1] || process.argv[2] || "");
let prompt = rawPrompt;
if (process.platform === "win32") {
  const promptPath = require("node:path");
  const relativePrompt = promptPath.relative(process.cwd(), rawPrompt);
  if (relativePrompt.startsWith(".." + promptPath.sep) || relativePrompt === ".." || promptPath.isAbsolute(relativePrompt)) {
    process.exit(1);
  }
  prompt = relativePrompt.replaceAll("\\\\", "/").replace(
    /^((?:Username|Password) for 'https:)\\/(?=[^/])/,
    "$1//",
  );
}
const username = process.env.${GIT_CREDENTIAL_USERNAME_ENV};
const password = process.env.${GIT_CREDENTIAL_PASSWORD_ENV};
const repository = process.env.${GIT_CREDENTIAL_REPOSITORY_ENV};
delete process.env.SYMPHONY_GIT_ASKPASS_MODE;
delete process.env.${GIT_CREDENTIAL_USERNAME_ENV};
delete process.env.${GIT_CREDENTIAL_PASSWORD_ENV};
delete process.env.${GIT_CREDENTIAL_REPOSITORY_ENV};
let expected;
let prompted;
const match = /^(Username|Password) for '([^']+)': ?$/.exec(prompt);
try {
  expected = new URL(String(repository || ""));
  prompted = new URL(String(match?.[2] || ""));
} catch {
  process.exit(1);
}
const safeExpected = expected.protocol === "https:" && expected.hostname === "github.com" && expected.port === "" &&
  expected.username === "" && expected.password === "" && expected.search === "" && expected.hash === "" &&
  /^\\/[a-z0-9][a-z0-9_.-]*\\/[a-z0-9][a-z0-9_.-]*\\.git$/.test(expected.pathname);
const safePrompt = prompted.protocol === "https:" && prompted.hostname === expected.hostname && prompted.port === "" &&
  prompted.password === "" && prompted.search === "" && prompted.hash === "" &&
  (prompted.pathname === "/" || prompted.pathname === expected.pathname);
const value = username === ${JSON.stringify(GITHUB_CREDENTIAL_USERNAME)} && safeExpected && safePrompt &&
    match?.[1] === "Username" && prompted.username === ""
  ? username
  : username === ${JSON.stringify(GITHUB_CREDENTIAL_USERNAME)} && safeExpected && safePrompt &&
      match?.[1] === "Password" && prompted.username === username
    ? password
    : undefined;
if (typeof value !== "string" || value.length === 0) process.exit(1);
require("node:fs").writeSync(1, value + "\\n");
process.exit(0);
`;

export class WorkspaceError extends Error {}

export type PreparedWorkspace = {
  path: string;
  jobId: string;
  workspaceKey: string;
  branch: string;
  repository: string;
  baseSha: string;
  gitConfigDigest: string;
  release: () => Promise<void>;
};

export type RunCommandOptions = {
  env?: NodeJS.ProcessEnv;
  signal?: AbortSignal;
  timeoutMs?: number;
  outputLimitBytes?: number;
};

export type RunCommand = (
  command: string,
  args: string[],
  options?: RunCommandOptions,
) => Promise<string>;

export type RepositoryCredentialProvider = (
  purpose: RepositoryCredentialPurpose,
  signal?: AbortSignal,
) => Promise<RepositoryCredential>;

export type ProcessLiveness = "alive" | "dead" | "unknown";

export type WorkspaceLockRecoveryOptions = {
  staleAfterMs?: number;
  hostname?: string;
  now?: () => number;
  processLiveness?: (pid: number) => ProcessLiveness | Promise<ProcessLiveness>;
};

export type WorkspaceManagerOptions = {
  root: string;
  stateRoot: string;
  allowedRepositories: string[];
  publicationCanary: string;
  environment?: NodeJS.ProcessEnv;
  gitExecutable: string;
  reparseProbeExecutable?: string;
  runCommand?: RunCommand;
  lockRecovery?: WorkspaceLockRecoveryOptions;
};

type WorkspaceLockKind = "workspace-lock" | "workspace-lock-guard";

type WorkspaceLockRecord = {
  version: typeof WORKSPACE_LOCK_VERSION;
  kind: WorkspaceLockKind;
  ownerId: string;
  workerInstanceId: string;
  processStartedAt: string;
  workspaceKey: string;
  jobId: string;
  pid: number;
  hostname: string;
  acquiredAt: string;
  workspaceRoot: string;
  workspacePath: string;
};

type ReadWorkspaceLock = {
  record: WorkspaceLockRecord;
  device: bigint;
  inode: bigint;
  modifiedAtRawMs: bigint;
  modifiedAtMs: number;
  size: number;
};

type GitCommandLimits = {
  timeoutMs: number;
  outputLimitBytes: number;
};

type GitCommandSecurity = {
  pinnedRepositoryUrl?: string;
  environment?: NodeJS.ProcessEnv;
  workspace?: string;
};

type GitHubTransport = {
  gitDirectory: string;
  environment: NodeJS.ProcessEnv;
};

type PublicationScanBudget = {
  deadlineAt: number;
  pathEntries: number;
  diffMetadataBytes: number;
  addedLines: number;
  patchBytes: number;
  commitMetadataBytes: number;
};

type PublicationCommit = {
  commit: string;
  parent: string;
};

export class WorkspaceManager {
  readonly #root: string;
  readonly #stateRoot: string;
  readonly #allowedRepositories: Set<string>;
  readonly #gitEnvironment: NodeJS.ProcessEnv;
  readonly #gitExecutable: string;
  readonly #reparseProbeExecutable: string | undefined;
  readonly #runCommand: RunCommand;
  readonly #askPassProgramPath: string;
  readonly #publicationCanary: string;
  readonly #workspaceLockStaleAfterMs: number;
  readonly #hostname: string;
  readonly #now: () => number;
  readonly #processLiveness: (pid: number) => ProcessLiveness | Promise<ProcessLiveness>;
  readonly #postCodexWorkspace = new AsyncLocalStorage<string>();
  #credentialResponderReady: Promise<void> | undefined;

  constructor(options: WorkspaceManagerOptions) {
    this.#root = path.resolve(options.root);
    this.#stateRoot = path.resolve(options.stateRoot);
    this.#allowedRepositories = new Set(options.allowedRepositories.map((repository) => repository.toLowerCase()));
    this.#gitEnvironment = gitEnvironment(options.environment ?? process.env, options.stateRoot);
    if (!path.isAbsolute(options.gitExecutable)) {
      throw new WorkspaceError("Pinned Git executable must be absolute");
    }
    this.#gitExecutable = options.gitExecutable;
    if (options.reparseProbeExecutable !== undefined && !path.isAbsolute(options.reparseProbeExecutable)) {
      throw new WorkspaceError("Pinned reparse scanner must be absolute");
    }
    this.#reparseProbeExecutable = options.reparseProbeExecutable;
    this.#runCommand = options.runCommand ?? runCommand;
    this.#publicationCanary = validatePublicationCanary(options.publicationCanary);
    this.#workspaceLockStaleAfterMs = validateWorkspaceLockStaleAfterMs(
      options.lockRecovery?.staleAfterMs ?? DEFAULT_WORKSPACE_LOCK_STALE_AFTER_MS,
    );
    this.#hostname = normalizeHostname(options.lockRecovery?.hostname ?? operatingSystemHostname());
    this.#now = options.lockRecovery?.now ?? Date.now;
    this.#processLiveness = options.lockRecovery?.processLiveness ?? processLiveness;
    this.#askPassProgramPath = path.join(
      this.#stateRoot,
      "git-credential-responder",
      "git-askpass.cjs",
    );
  }

  async prepare(
    job: JobAssignment,
    credentialProvider: RepositoryCredentialProvider,
    signal?: AbortSignal,
  ): Promise<PreparedWorkspace> {
    const repository = validateAssignment(job, this.#allowedRepositories);
    const repositoryUrl = canonicalGitHubRepositoryUrl(repository);
    await Promise.all([
      mkdir(this.#root, { recursive: true }),
      mkdir(path.join(this.#stateRoot, "git-home"), { recursive: true, mode: 0o700 }),
      mkdir(path.join(this.#stateRoot, "empty-hooks"), { recursive: true, mode: 0o700 }),
      mkdir(path.join(this.#stateRoot, "workspace-locks"), { recursive: true, mode: 0o700 }),
    ]);
    await this.#ensureCredentialResponder();
    await this.#validateRef(job.branch, signal);
    await this.#validateRef(job.repository.defaultBranch, signal);
    const canonicalRoot = await realpath(this.#root);
    const workspace = path.resolve(canonicalRoot, job.workspaceKey);

    if (!isContained(canonicalRoot, workspace)) {
      throw new WorkspaceError("Workspace key resolves outside the configured root");
    }

    const release = await this.#acquireWorkspaceLock(
      job.workspaceKey,
      job.id,
      canonicalRoot,
      workspace,
    );
    try {
      if (await exists(workspace)) {
        const canonicalWorkspace = await this.#verifyExistingWorkspace(
          workspace,
          canonicalRoot,
          job,
          repository,
          credentialProvider,
          signal,
        );
        const baseSha = await this.#baseSha(canonicalWorkspace, job, signal);
        await this.#assertCleanAtBase(canonicalWorkspace, baseSha, signal);
        const gitConfigDigest = await this.#gitConfigDigest(canonicalWorkspace, signal);
        return {
          path: canonicalWorkspace,
          jobId: job.id,
          workspaceKey: job.workspaceKey,
          branch: job.branch,
          repository,
          baseSha,
          gitConfigDigest,
          release,
        };
      }

      await this.#git([
        "-C",
        canonicalRoot,
        "init",
        "--quiet",
        "--template=",
        "--",
        workspace,
      ], signal);
      const canonicalWorkspace = await realpath(workspace);
      if (!isContained(canonicalRoot, canonicalWorkspace)) {
        throw new WorkspaceError("Initialized workspace resolves outside the configured root");
      }
      await this.#git([
        "-C",
        canonicalWorkspace,
        "remote",
        "add",
        "origin",
        repositoryUrl,
      ], signal);
      await this.#assertSafePublicationRepositoryState(canonicalWorkspace, signal);
      await this.#withCredential(credentialProvider, "fetch", signal, (credential) =>
        this.#fetchDefaultBranch(
          canonicalWorkspace,
          job.repository.defaultBranch,
          repositoryUrl,
          signal,
          credential,
        ),
      );

      const baseSha = await this.#baseSha(canonicalWorkspace, job, signal);
      await this.#git([
        "-C",
        canonicalWorkspace,
        "switch",
        "--create",
        job.branch,
        baseSha,
      ], signal);
      await this.#verifyRepositoryIdentity(canonicalWorkspace, canonicalRoot, repository, signal);
      await this.#assertSafeLocalGitConfig(canonicalWorkspace, signal);
      await this.#hardenLocalGitConfig(canonicalWorkspace, signal);
      await this.#assertCleanAtBase(canonicalWorkspace, baseSha, signal);
      const gitConfigDigest = await this.#gitConfigDigest(canonicalWorkspace, signal);
      return {
        path: canonicalWorkspace,
        jobId: job.id,
        workspaceKey: job.workspaceKey,
        branch: job.branch,
        repository,
        baseSha,
        gitConfigDigest,
        release,
      };
    } catch (error) {
      await release();
      throw error;
    }
  }

  async finalize(
    workspace: PreparedWorkspace,
    job: JobAssignment,
    credentialProvider: RepositoryCredentialProvider,
    signal?: AbortSignal,
  ): Promise<string> {
    const canonicalRoot = await realpath(this.#root);
    const canonicalWorkspace = await realpath(workspace.path);
    if (!samePath(canonicalWorkspace, workspace.path) || !isContained(canonicalRoot, canonicalWorkspace)) {
      throw new WorkspaceError("Prepared workspace identity changed before finalization");
    }
    if (
      job.id !== workspace.jobId ||
      job.workspaceKey !== workspace.workspaceKey ||
      job.branch !== workspace.branch ||
      repositoryFromCloneUrl(job.repository.cloneUrl) !== workspace.repository ||
      job.repository.baseSha.toLowerCase() !== workspace.baseSha.toLowerCase()
    ) {
      throw new WorkspaceError("Prepared workspace no longer matches its assigned job, repository, and base commit");
    }
    return await this.#postCodexWorkspace.run(canonicalWorkspace, async () => {
    await this.#assertNoWorktreeReparsePoints(canonicalWorkspace, signal);
    await this.#verifyRepositoryIdentity(canonicalWorkspace, canonicalRoot, workspace.repository, signal);
    await this.#assertSafeLocalGitConfig(canonicalWorkspace, signal);
    if ((await this.#gitConfigDigest(canonicalWorkspace, signal)) !== workspace.gitConfigDigest) {
      throw new WorkspaceError("Local Git configuration changed while Codex was running");
    }
    await this.#assertSafePublicationRepositoryState(canonicalWorkspace, signal);

    const currentBranch = (await this.#git(["-C", canonicalWorkspace, "branch", "--show-current"], signal)).trim();
    if (currentBranch !== job.branch) {
      throw new WorkspaceError("Codex changed away from the assigned branch");
    }

    const status = await this.#git([
      "-C",
      canonicalWorkspace,
      "status",
      "--porcelain=v1",
      "-z",
      "--untracked-files=all",
    ], signal);
    if (status !== "") {
      await this.#assertNoWorktreeReparsePoints(canonicalWorkspace, signal);
      await this.#git(["-C", canonicalWorkspace, "add", "--all"], signal);
      const scannedTree = await this.#assertStagedAddedContentSafe(canonicalWorkspace, signal);
      await this.#git([
        "-C",
        canonicalWorkspace,
        "commit",
        "--no-gpg-sign",
        "--no-verify",
        "--message",
        `Symphony job ${job.id}`,
      ], signal);
      const committedTree = (await this.#git([
        "-C",
        canonicalWorkspace,
        "rev-parse",
        "HEAD^{tree}",
      ], signal)).trim();
      if (committedTree.toLowerCase() !== scannedTree.toLowerCase()) {
        throw new WorkspaceError("Committed tree does not match the tree that passed the publication scan");
      }
    }

    const remaining = await this.#git([
      "-C",
      canonicalWorkspace,
      "status",
      "--porcelain=v1",
      "-z",
      "--untracked-files=all",
    ], signal);
    if (remaining !== "") {
      throw new WorkspaceError("Workspace is not clean after creating the job commit");
    }

    const headSha = (await this.#git(["-C", canonicalWorkspace, "rev-parse", "HEAD^{commit}"], signal)).trim();
    if (!/^(?:[a-f0-9]{40}|[a-f0-9]{64})$/i.test(headSha)) {
      throw new WorkspaceError("Git returned an invalid job commit identifier");
    }
    await this.#git(["-C", canonicalWorkspace, "merge-base", "--is-ancestor", workspace.baseSha, headSha], signal);
    if (headSha === workspace.baseSha) {
      throw new WorkspaceError("Codex completed without producing a commit");
    }
    const mergeCommits = await this.#git([
      "-C",
      canonicalWorkspace,
      "rev-list",
      "--merges",
      `${workspace.baseSha}..${headSha}`,
    ], signal);
    if (mergeCommits.trim() !== "") {
      throw new WorkspaceError("Codex produced merge commits outside the linear job branch contract");
    }
    await this.#git([
      "-C",
      canonicalWorkspace,
      "diff",
      "--no-ext-diff",
      "--check",
      `${workspace.baseSha}..${headSha}`,
    ], signal);
    await this.#assertCommitRangeAddedContentSafe(
      canonicalWorkspace,
      workspace.baseSha,
      headSha,
      signal,
    );
    await this.#assertNoWorktreeReparsePoints(canonicalWorkspace, signal);
    await this.#assertSafePublicationRepositoryState(canonicalWorkspace, signal);
    const repositoryUrl = canonicalGitHubRepositoryUrl(workspace.repository);
    await this.#assertNoWorktreeReparsePoints(canonicalWorkspace, signal);
    await this.#withCredential(credentialProvider, "push", signal, (credential) =>
      this.#withGitHubTransport(canonicalWorkspace, signal, async (transport) => {
        await this.#git([
          `--git-dir=${transport.gitDirectory}`,
          "push",
          "--porcelain",
          "--no-signed",
          "--no-verify",
          "--",
          repositoryUrl,
          `${headSha}:refs/heads/${workspace.branch}`,
        ], signal, credential, undefined, {
          pinnedRepositoryUrl: repositoryUrl,
          environment: transport.environment,
          workspace: canonicalWorkspace,
        });
        const remote = await this.#git([
          `--git-dir=${transport.gitDirectory}`,
          "ls-remote",
          "--exit-code",
          "--refs",
          "--",
          repositoryUrl,
          `refs/heads/${workspace.branch}`,
        ], signal, credential, undefined, {
          pinnedRepositoryUrl: repositoryUrl,
          environment: transport.environment,
          workspace: canonicalWorkspace,
        });
        assertRemoteHead(remote, workspace.branch, headSha);
      }),
    );
    return headSha;
    });
  }

  async #verifyExistingWorkspace(
    workspace: string,
    canonicalRoot: string,
    job: JobAssignment,
    repository: string,
    credentialProvider: RepositoryCredentialProvider,
    signal?: AbortSignal,
  ): Promise<string> {
    const canonicalWorkspace = await realpath(workspace);
    if (!isContained(canonicalRoot, canonicalWorkspace)) {
      throw new WorkspaceError("Existing workspace resolves outside the configured root");
    }

    await this.#verifyRepositoryIdentity(canonicalWorkspace, canonicalRoot, repository, signal);
    await this.#assertSafeLocalGitConfig(canonicalWorkspace, signal);
    await this.#assertSafePublicationRepositoryState(canonicalWorkspace, signal);
    await this.#withCredential(credentialProvider, "fetch", signal, (credential) => this.#fetchDefaultBranch(
      canonicalWorkspace,
      job.repository.defaultBranch,
      canonicalGitHubRepositoryUrl(repository),
      signal,
      credential,
    ));
    await this.#git(["-C", canonicalWorkspace, "rev-parse", "--is-inside-work-tree"], signal);
    const currentBranch = (await this.#git([
      "-C",
      canonicalWorkspace,
      "branch",
      "--show-current",
    ], signal)).trim();

    if (currentBranch !== job.branch) {
      throw new WorkspaceError(
        `Existing workspace is on ${JSON.stringify(currentBranch)}, expected ${JSON.stringify(job.branch)}`,
      );
    }
    await this.#hardenLocalGitConfig(canonicalWorkspace, signal);
    return canonicalWorkspace;
  }

  async #assertStagedAddedContentSafe(workspace: string, signal?: AbortSignal): Promise<string> {
    const treeBeforeScan = await this.#stagedTree(workspace, signal);
    await this.#assertDiffAddedContentSafe(
      workspace,
      ["--cached"],
      newPublicationScanBudget(),
      signal,
    );
    const treeAfterScan = await this.#stagedTree(workspace, signal);
    if (treeAfterScan !== treeBeforeScan) {
      throw new WorkspaceError("Staged tree changed during the publication scan");
    }
    return treeBeforeScan;
  }

  async #assertCommitRangeAddedContentSafe(
    workspace: string,
    baseSha: string,
    headSha: string,
    signal?: AbortSignal,
  ): Promise<void> {
    const budget = newPublicationScanBudget();
    const commitList = await this.#git([
      "-C",
      workspace,
      "rev-list",
      "--reverse",
      "--topo-order",
      "--parents",
      `${baseSha}..${headSha}`,
    ], signal, undefined, scanCommandLimits(budget, MAX_PUBLICATION_COMMIT_LIST_BYTES));
    const commits = parsePublicationCommitChain(commitList, baseSha, headSha);

    for (const entry of commits) {
      const remainingCommitBytes = MAX_PUBLICATION_COMMIT_METADATA_BYTES - budget.commitMetadataBytes;
      if (remainingCommitBytes <= 0) {
        throw new WorkspaceError("Commit metadata exceeds the publication scan limit");
      }
      const rawCommit = await this.#git([
        "-C",
        workspace,
        "cat-file",
        "commit",
        entry.commit,
      ], signal, undefined, scanCommandLimits(
        budget,
        Math.min(MAX_PUBLICATION_COMMIT_OBJECT_BYTES, remainingCommitBytes),
      ));
      budget.commitMetadataBytes += Buffer.byteLength(rawCommit, "utf8");
      assertSafePublicationCommit(rawCommit, entry, this.#publicationCanary);
      await this.#assertDiffAddedContentSafe(
        workspace,
        [`${entry.parent}..${entry.commit}`],
        budget,
        signal,
      );
    }
  }

  async #assertDiffAddedContentSafe(
    workspace: string,
    selector: string[],
    budget: PublicationScanBudget,
    signal?: AbortSignal,
  ): Promise<void> {
    const commonDiffArguments = [
      "-C",
      workspace,
      "diff",
      "--no-ext-diff",
      "--no-textconv",
      "--no-renames",
      "--diff-filter=ACMRTUXB",
      ...selector,
    ];
    const remainingDiffMetadataBytes = MAX_PUBLICATION_DIFF_METADATA_BYTES - budget.diffMetadataBytes;
    if (remainingDiffMetadataBytes <= 0) {
      throw new WorkspaceError("Publication diff metadata exceeds its aggregate limit");
    }
    const pathOutput = await this.#git([
      ...commonDiffArguments,
      "--name-only",
      "-z",
      "--",
    ], signal, undefined, scanCommandLimits(
      budget,
      Math.min(MAX_STAGED_PATH_LIST_BYTES, remainingDiffMetadataBytes),
    ));
    budget.diffMetadataBytes += Buffer.byteLength(pathOutput, "utf8");
    const paths = parseStagedPaths(pathOutput);
    if (paths.length === 0) {
      return;
    }
    budget.pathEntries += paths.length;
    if (budget.pathEntries > MAX_STAGED_PATHS) {
      throw new WorkspaceError("Publication path count exceeds its aggregate limit");
    }
    const pathDetection = detectPublicationCredential(paths.join("\n"), this.#publicationCanary);
    if (pathDetection) {
      throw new WorkspaceError(`Staged path contains prohibited ${pathDetection} material`);
    }

    const remainingNumstatBytes = MAX_PUBLICATION_DIFF_METADATA_BYTES - budget.diffMetadataBytes;
    if (remainingNumstatBytes <= 0) {
      throw new WorkspaceError("Publication diff metadata exceeds its aggregate limit");
    }
    const numstatOutput = await this.#git([
      ...commonDiffArguments,
      "--numstat",
      "-z",
      "--",
    ], signal, undefined, scanCommandLimits(
      budget,
      Math.min(MAX_STAGED_PATH_LIST_BYTES, remainingNumstatBytes),
    ));
    budget.diffMetadataBytes += Buffer.byteLength(numstatOutput, "utf8");
    const expectedAddedLines = parseStagedNumstat(numstatOutput, paths);
    budget.addedLines += expectedAddedLines;
    if (budget.addedLines > MAX_STAGED_ADDED_LINES) {
      throw new WorkspaceError("Publication added content exceeds its aggregate line limit");
    }
    const remainingPatchBytes = MAX_STAGED_DIFF_BYTES - budget.patchBytes;
    if (remainingPatchBytes <= 0) {
      throw new WorkspaceError("Publication patch exceeds its aggregate byte limit");
    }
    const patch = await this.#git([
      ...commonDiffArguments,
      "--unified=0",
      "--no-color",
      "--",
    ], signal, undefined, scanCommandLimits(budget, remainingPatchBytes));
    budget.patchBytes += Buffer.byteLength(patch, "utf8");
    const addedContent = extractStagedAddedContent(patch, expectedAddedLines);
    const detection = detectPublicationCredential(addedContent, this.#publicationCanary);
    if (detection) {
      throw new WorkspaceError(`Staged added content contains prohibited ${detection} material`);
    }
  }

  async #stagedTree(workspace: string, signal?: AbortSignal): Promise<string> {
    const tree = (await this.#git([
      "-C",
      workspace,
      "write-tree",
    ], signal, undefined, {
      timeoutMs: STAGED_SCAN_TIMEOUT_MS,
      outputLimitBytes: 256,
    })).trim().toLowerCase();
    if (!/^(?:[a-f0-9]{40}|[a-f0-9]{64})$/u.test(tree)) {
      throw new WorkspaceError("Git returned an invalid staged tree identifier");
    }
    return tree;
  }

  async #baseSha(workspace: string, job: JobAssignment, signal?: AbortSignal): Promise<string> {
    const actual = (await this.#git([
      "-C",
      workspace,
      "rev-parse",
      `${job.repository.baseSha}^{commit}`,
    ], signal)).trim();

    if (actual.toLowerCase() !== job.repository.baseSha.toLowerCase()) {
      throw new WorkspaceError(
        `Repository base commit ${actual} does not match assigned commit ${job.repository.baseSha}`,
      );
    }
    await this.#git([
      "-C",
      workspace,
      "merge-base",
      "--is-ancestor",
      actual,
      `origin/${job.repository.defaultBranch}^{commit}`,
    ], signal);
    return actual;
  }

  async #fetchDefaultBranch(
    workspace: string,
    defaultBranch: string,
    repositoryUrl: string,
    signal: AbortSignal | undefined,
    credential: RepositoryCredential,
  ): Promise<void> {
    await this.#withGitHubTransport(workspace, signal, async (transport) => {
      const fetchedRef = "refs/symphony/fetched-default";
      await this.#git([
        `--git-dir=${transport.gitDirectory}`,
        "fetch",
        "--no-tags",
        "--no-write-fetch-head",
        "--force",
        "--",
        repositoryUrl,
        `+refs/heads/${defaultBranch}:${fetchedRef}`,
      ], signal, credential, undefined, {
        pinnedRepositoryUrl: repositoryUrl,
        environment: transport.environment,
        workspace,
      });
      const fetchedSha = (await this.#git([
        `--git-dir=${transport.gitDirectory}`,
        "rev-parse",
        `${fetchedRef}^{commit}`,
      ], signal, undefined, undefined, { environment: transport.environment })).trim();
      if (!/^(?:[a-f0-9]{40}|[a-f0-9]{64})$/iu.test(fetchedSha)) {
        throw new WorkspaceError("Git returned an invalid fetched default-branch identifier");
      }
      await this.#git([
        "-C",
        workspace,
        "update-ref",
        `refs/remotes/origin/${defaultBranch}`,
        fetchedSha,
      ], signal);
    });
  }

  async #assertCleanAtBase(workspace: string, baseSha: string, signal?: AbortSignal): Promise<void> {
    const headSha = (await this.#git(["-C", workspace, "rev-parse", "HEAD^{commit}"], signal)).trim();
    if (headSha.toLowerCase() !== baseSha.toLowerCase()) {
      throw new WorkspaceError("Existing workspace is not at the assigned base commit");
    }
    const status = await this.#git([
      "-C",
      workspace,
      "status",
      "--porcelain=v1",
      "-z",
      "--untracked-files=all",
    ], signal);
    if (status !== "") {
      throw new WorkspaceError("Existing workspace is not clean at the assigned base commit");
    }
  }

  async #verifyRepositoryIdentity(
    workspace: string,
    canonicalRoot: string,
    expectedRepository: string,
    signal?: AbortSignal,
  ): Promise<void> {
    const commonDirValue = (await this.#git(["-C", workspace, "rev-parse", "--git-common-dir"], signal)).trim();
    const commonDir = await realpath(path.resolve(workspace, commonDirValue));
    if (!isContained(canonicalRoot, commonDir) || !isContained(workspace, commonDir)) {
      throw new WorkspaceError("Git common directory resolves outside the assigned workspace");
    }

    const origin = (await this.#git(["-C", workspace, "remote", "get-url", "origin"], signal)).trim();
    if (repositoryFromCloneUrl(origin) !== expectedRepository) {
      throw new WorkspaceError("Existing workspace origin does not match the assigned repository");
    }
    const pushOrigin = (await this.#git([
      "-C",
      workspace,
      "remote",
      "get-url",
      "--push",
      "origin",
    ], signal)).trim();
    if (pushOrigin !== origin || repositoryFromCloneUrl(pushOrigin) !== expectedRepository) {
      throw new WorkspaceError("Existing workspace push origin does not match its credential-free fetch origin");
    }
  }

  async #assertSafePublicationRepositoryState(
    workspace: string,
    signal?: AbortSignal,
  ): Promise<void> {
    const canonicalRoot = await realpath(this.#root);
    const canonicalWorkspace = await realpath(workspace);
    const commonDirValue = (await this.#git([
      "-C",
      canonicalWorkspace,
      "rev-parse",
      "--git-common-dir",
    ], signal)).trim();
    const commonDir = await realpath(path.resolve(canonicalWorkspace, commonDirValue));
    const objectDirectory = await realpath(path.join(commonDir, "objects"));
    if (
      !isContained(canonicalRoot, canonicalWorkspace) ||
      !isContained(canonicalRoot, commonDir) ||
      !isContained(canonicalWorkspace, commonDir) ||
      !isContained(commonDir, objectDirectory)
    ) {
      throw new WorkspaceError("Publication Git metadata resolves outside the assigned workspace");
    }

    const prohibitedPaths = [
      { candidate: path.join(commonDir, "refs", "replace"), kind: "replacement refs" },
      { candidate: path.join(commonDir, "info", "grafts"), kind: "commit grafts" },
      { candidate: path.join(objectDirectory, "info", "alternates"), kind: "alternate object stores" },
      { candidate: path.join(commonDir, "shallow"), kind: "shallow history" },
    ] as const;
    await assertPublicationMetadataAbsent(prohibitedPaths);
    const replacementRefs = await this.#git([
      "-C",
      canonicalWorkspace,
      "for-each-ref",
      "--format=%(refname)",
      "refs/replace/",
    ], signal, undefined, {
      timeoutMs: STAGED_SCAN_TIMEOUT_MS,
      outputLimitBytes: MAX_STAGED_PATH_LIST_BYTES,
    });
    if (replacementRefs !== "") {
      throw new WorkspaceError("Publication repository contains prohibited replacement refs");
    }
    await assertPublicationMetadataAbsent(prohibitedPaths);
  }

  async #hardenLocalGitConfig(workspace: string, signal?: AbortSignal): Promise<void> {
    await this.#git(["-C", workspace, "config", "--local", "--replace-all", "credential.helper", ""], signal);
    await this.#git(["-C", workspace, "config", "--local", "--replace-all", "user.name", "Local Symphony Worker"], signal);
    await this.#git(["-C", workspace, "config", "--local", "--replace-all", "user.email", "symphony-worker@localhost"], signal);
  }

  async #assertSafeLocalGitConfig(workspace: string, signal?: AbortSignal): Promise<void> {
    const names = await this.#git([
      "-C",
      workspace,
      "config",
      "--local",
      "--no-includes",
      "--null",
      "--name-only",
      "--list",
    ], signal);
    const unsafe = names.split("\0").filter(Boolean).find(isUnsafeLocalGitConfigKey);
    if (unsafe) {
      throw new WorkspaceError(`Local Git configuration contains prohibited key ${JSON.stringify(unsafe)}`);
    }
  }

  async #gitConfigDigest(workspace: string, signal?: AbortSignal): Promise<string> {
    const config = await this.#git([
      "-C",
      workspace,
      "config",
      "--local",
      "--no-includes",
      "--null",
      "--list",
    ], signal);
    return createHash("sha256").update(config).digest("hex");
  }

  async #validateRef(ref: string, signal?: AbortSignal): Promise<void> {
    await this.#git(["check-ref-format", "--branch", ref], signal);
  }

  async #withCredential<T>(
    provider: RepositoryCredentialProvider,
    purpose: RepositoryCredentialPurpose,
    signal: AbortSignal | undefined,
    operation: (credential: RepositoryCredential) => Promise<T>,
  ): Promise<T> {
    const credential = await provider(purpose, signal);
    assertUsableCredential(credential);
    return operation(credential);
  }

  async #ensureCredentialResponder(): Promise<void> {
    if (!this.#credentialResponderReady) {
      this.#credentialResponderReady = writeCredentialResponder(
        this.#stateRoot,
        this.#askPassProgramPath,
      ).catch((error) => {
        this.#credentialResponderReady = undefined;
        throw error;
      });
    }
    await this.#credentialResponderReady;
  }

  async #withGitHubTransport<T>(
    workspace: string | undefined,
    signal: AbortSignal | undefined,
    operation: (transport: GitHubTransport) => Promise<T>,
  ): Promise<T> {
    const transportParent = path.join(this.#stateRoot, "git-transports");
    await mkdir(transportParent, { recursive: true, mode: 0o700 });
    const canonicalStateRoot = await realpath(this.#stateRoot);
    const canonicalTransportParent = await realpath(transportParent);
    if (!isContained(canonicalStateRoot, canonicalTransportParent)) {
      throw new WorkspaceError("Git transport directory resolves outside the configured state root");
    }

    const transportPath = await mkdtemp(path.join(canonicalTransportParent, "transport-"));
    const canonicalTransportPath = await realpath(transportPath);
    if (!isDirectChild(canonicalTransportParent, canonicalTransportPath)) {
      throw new WorkspaceError("Ephemeral Git transport resolves outside its private parent");
    }

    try {
      await this.#git([
        "-C",
        canonicalTransportPath,
        "init",
        "--bare",
        "--quiet",
      ], signal);
      const globalConfig = path.join(canonicalTransportPath, "isolated-global-config");
      await writeFile(globalConfig, "", { encoding: "utf8", mode: 0o600 });
      const environment: NodeJS.ProcessEnv = {
        GIT_CONFIG_GLOBAL: globalConfig,
        GIT_CONFIG_NOSYSTEM: "1",
        GIT_NO_REPLACE_OBJECTS: "1",
      };
      if (workspace) {
        environment.GIT_OBJECT_DIRECTORY = await this.#workspaceObjectDirectory(workspace, signal);
      }
      return await operation({
        gitDirectory: canonicalTransportPath,
        environment,
      });
    } finally {
      if (!isDirectChild(canonicalTransportParent, canonicalTransportPath)) {
        throw new WorkspaceError("Refusing to clean up an uncontained Git transport directory");
      }
      await rm(canonicalTransportPath, { recursive: true, force: true });
    }
  }

  async #workspaceObjectDirectory(workspace: string, signal?: AbortSignal): Promise<string> {
    const canonicalRoot = await realpath(this.#root);
    const canonicalWorkspace = await realpath(workspace);
    const commonDirValue = (await this.#git([
      "-C",
      canonicalWorkspace,
      "rev-parse",
      "--git-common-dir",
    ], signal)).trim();
    const commonDir = await realpath(path.resolve(canonicalWorkspace, commonDirValue));
    const objectDirectory = await realpath(path.join(commonDir, "objects"));
    if (
      !isContained(canonicalRoot, canonicalWorkspace) ||
      !isContained(canonicalRoot, commonDir) ||
      !isContained(canonicalWorkspace, commonDir) ||
      !isContained(commonDir, objectDirectory)
    ) {
      throw new WorkspaceError("Git object directory resolves outside the assigned workspace");
    }
    return objectDirectory;
  }

  async #git(
    args: string[],
    signal?: AbortSignal,
    credential?: RepositoryCredential,
    limits?: GitCommandLimits,
    security: GitCommandSecurity = {},
  ): Promise<string> {
    const postCodexWorkspace = this.#postCodexWorkspace.getStore();
    if (postCodexWorkspace) {
      await this.#assertNoWorktreeReparsePoints(postCodexWorkspace, signal);
    }
    let credentialHardening: string[] = [];
    const isolatedEnvironment = {
      ...this.#gitEnvironment,
      ...security.environment,
      GIT_NO_REPLACE_OBJECTS: "1",
    };
    let environment: NodeJS.ProcessEnv = isolatedEnvironment;
    if (credential) {
      const pinnedRepositoryUrl = security.pinnedRepositoryUrl;
      if (
        !pinnedRepositoryUrl ||
        canonicalGitHubRepositoryUrl(repositoryFromCloneUrl(pinnedRepositoryUrl)) !== pinnedRepositoryUrl ||
        !args.includes(pinnedRepositoryUrl)
      ) {
        throw new WorkspaceError("Credentialed Git command is not pinned to its exact GitHub repository URL");
      }
      if (!security.workspace) {
        throw new WorkspaceError("Credentialed Git command is not bound to its validated workspace");
      }
      await this.#assertSafePublicationRepositoryState(security.workspace, signal);
      environment = credentialEnvironment(
        isolatedEnvironment,
        this.#askPassProgramPath,
        credential,
        pinnedRepositoryUrl,
      );
      credentialHardening = credentialedGitConfiguration(pinnedRepositoryUrl);
    }
    const output = await this.#runCommand(this.#gitExecutable, [
      "-c",
      "credential.helper=",
      "-c",
      "core.askPass=",
      "-c",
      `core.hooksPath=${path.join(this.#stateRoot, "empty-hooks")}`,
      "-c",
      "core.fsmonitor=false",
      "-c",
      "push.default=nothing",
      ...credentialHardening,
      ...args,
    ], {
      env: environment,
      ...(signal ? { signal } : {}),
      timeoutMs: limits?.timeoutMs ?? DEFAULT_GIT_TIMEOUT_MS,
      outputLimitBytes: limits?.outputLimitBytes ?? DEFAULT_OUTPUT_LIMIT_BYTES,
    });
    if (Buffer.byteLength(output, "utf8") > (limits?.outputLimitBytes ?? DEFAULT_OUTPUT_LIMIT_BYTES)) {
      throw new WorkspaceError("Git returned output beyond its configured limit");
    }
    return output;
  }

  async #assertNoWorktreeReparsePoints(workspace: string, signal?: AbortSignal): Promise<void> {
    const deadline = Date.now() + WORKTREE_SCAN_TIMEOUT_MS;
    const rootBefore = await lstat(workspace, { bigint: true });
    if (!rootBefore.isDirectory() || rootBefore.isSymbolicLink()) {
      throw new WorkspaceError("Workspace root became a reparse point before publication");
    }
    const pending: Array<{ directory: string; depth: number }> = [{ directory: workspace, depth: 0 }];
    let entries = 0;
    while (pending.length > 0) {
      if (signal?.aborted) {
        throw signal.reason instanceof Error ? signal.reason : new WorkspaceError("Worktree scan canceled");
      }
      if (Date.now() > deadline) {
        throw new WorkspaceError("Bounded worktree reparse scan exceeded its deadline");
      }
      const current = pending.pop()!;
      const directoryBefore = await lstat(current.directory, { bigint: true });
      if (!directoryBefore.isDirectory() || directoryBefore.isSymbolicLink()) {
        throw new WorkspaceError("Worktree contains a directory symlink, junction, or reparse point");
      }
      const children = await readdir(current.directory, { withFileTypes: true });
      for (const child of children) {
        entries += 1;
        if (entries > MAX_WORKTREE_SCAN_ENTRIES) {
          throw new WorkspaceError("Worktree reparse scan exceeded its bounded entry count");
        }
        const childPath = path.join(current.directory, child.name);
        const metadata = await lstat(childPath, { bigint: true });
        if (metadata.isSymbolicLink() || child.isSymbolicLink()) {
          throw new WorkspaceError("Worktree contains a symbolic link, junction, or reparse point");
        }
        if (metadata.isDirectory()) {
          if (current.depth >= MAX_WORKTREE_SCAN_DEPTH) {
            throw new WorkspaceError("Worktree reparse scan exceeded its bounded depth");
          }
          pending.push({ directory: childPath, depth: current.depth + 1 });
        } else {
          if (!metadata.isFile()) {
            throw new WorkspaceError("Worktree contains a non-regular filesystem object");
          }
          if (metadata.nlink !== 1n) {
            throw new WorkspaceError("Worktree contains a multiply linked regular file");
          }
        }
      }
      const directoryAfter = await lstat(current.directory, { bigint: true });
      if (!directoryAfter.isDirectory() || directoryAfter.isSymbolicLink() ||
          directoryAfter.dev !== directoryBefore.dev || directoryAfter.ino !== directoryBefore.ino ||
          directoryAfter.mtimeMs !== directoryBefore.mtimeMs) {
        throw new WorkspaceError("Worktree changed during the no-follow reparse scan");
      }
    }
    const rootAfter = await lstat(workspace, { bigint: true });
    if (rootAfter.dev !== rootBefore.dev || rootAfter.ino !== rootBefore.ino ||
        rootAfter.mtimeMs !== rootBefore.mtimeMs) {
      throw new WorkspaceError("Workspace identity changed during the no-follow reparse scan");
    }
    if (this.#reparseProbeExecutable) {
      const raw = await runCommand(
        this.#reparseProbeExecutable,
        [
          "--scan-tree",
          workspace,
          String(MAX_WORKTREE_SCAN_ENTRIES),
          String(MAX_WORKTREE_SCAN_DEPTH),
          String(WORKTREE_SCAN_TIMEOUT_MS),
        ],
        {
          ...(signal ? { signal } : {}),
          env: this.#gitEnvironment,
          timeoutMs: WORKTREE_SCAN_TIMEOUT_MS,
          outputLimitBytes: 4_096,
        },
      );
      let result: unknown;
      try {
        result = JSON.parse(raw.trim());
      } catch {
        throw new WorkspaceError("Native worktree reparse scan returned invalid JSON");
      }
      if (!isRecord(result) || Object.keys(result).sort().join(",") !== "entries,safe" ||
          result.safe !== true || !Number.isSafeInteger(result.entries) ||
          (result.entries as number) < 1 || (result.entries as number) > MAX_WORKTREE_SCAN_ENTRIES) {
        throw new WorkspaceError("Native worktree reparse scan was inconclusive or unsafe");
      }
    }
  }

  async #acquireWorkspaceLock(
    workspaceKey: string,
    jobId: string,
    canonicalWorkspaceRoot: string,
    workspacePath: string,
  ): Promise<() => Promise<void>> {
    const canonicalStateRoot = await realpath(this.#stateRoot);
    const canonicalLockRoot = await realpath(path.join(this.#stateRoot, "workspace-locks"));
    if (!isContained(canonicalStateRoot, canonicalLockRoot)) {
      throw new WorkspaceError("Workspace lock directory resolves outside the configured state root");
    }

    const lockName = createHash("sha256").update(workspaceKey.toLowerCase()).digest("hex");
    const lockPath = path.resolve(canonicalLockRoot, `${lockName}.lock`);
    const guardPath = path.resolve(canonicalLockRoot, `${lockName}.guard`);
    if (
      !isDirectChild(canonicalLockRoot, lockPath) ||
      !isDirectChild(canonicalLockRoot, guardPath) ||
      !isContained(canonicalWorkspaceRoot, workspacePath)
    ) {
      throw new WorkspaceError("Workspace lock path resolves outside its configured root");
    }

    const acquiredAt = new Date(this.#currentTime()).toISOString();
    const target = {
      workspaceKey,
      jobId,
      pid: process.pid,
      hostname: this.#hostname,
      acquiredAt,
      workspaceRoot: canonicalWorkspaceRoot,
      workspacePath,
    };
    const guard = createWorkspaceLockRecord("workspace-lock-guard", target);
    const ownedLock = createWorkspaceLockRecord("workspace-lock", target);

    try {
      await writeExclusiveWorkspaceLock(guardPath, guard);
    } catch (error) {
      if ((error as NodeJS.ErrnoException).code === "EEXIST") {
        throw new WorkspaceError("Workspace ownership reconciliation is already active or unreconciled");
      }
      throw error;
    }

    try {
      try {
        await writeExclusiveWorkspaceLock(lockPath, ownedLock);
      } catch (error) {
        if ((error as NodeJS.ErrnoException).code !== "EEXIST") {
          throw error;
        }
        await this.#recoverStaleWorkspaceLock(
          lockPath,
          workspaceKey,
          canonicalWorkspaceRoot,
          workspacePath,
        );
        await writeExclusiveWorkspaceLock(lockPath, ownedLock);
      }
    } finally {
      await removeExactWorkspaceLock(guardPath, guard);
    }

    let released = false;
    return async () => {
      if (released) {
        return;
      }
      await removeExactWorkspaceLock(lockPath, ownedLock);
      released = true;
    };
  }

  async #recoverStaleWorkspaceLock(
    lockPath: string,
    workspaceKey: string,
    canonicalWorkspaceRoot: string,
    workspacePath: string,
  ): Promise<void> {
    const existing = await readWorkspaceLock(lockPath);
    const { record } = existing;
    const now = this.#currentTime();
    const acquiredAtMs = Date.parse(record.acquiredAt);
    if (
      now - acquiredAtMs < this.#workspaceLockStaleAfterMs ||
      now - existing.modifiedAtMs < this.#workspaceLockStaleAfterMs
    ) {
      throw new WorkspaceError("Workspace is already owned by another active or unreconciled run");
    }

    if (
      record.kind !== "workspace-lock" ||
      record.workspaceKey.toLowerCase() !== workspaceKey.toLowerCase() ||
      !samePath(record.workspaceRoot, canonicalWorkspaceRoot) ||
      !samePath(record.workspacePath, workspacePath) ||
      !isContained(canonicalWorkspaceRoot, record.workspacePath) ||
      record.hostname !== this.#hostname
    ) {
      throw new WorkspaceError("Workspace lock identity is invalid or ambiguous; operator cleanup is required");
    }

    if (record.pid === process.pid) {
      if (
        record.workerInstanceId === WORKER_INSTANCE_ID &&
        record.processStartedAt === PROCESS_STARTED_AT
      ) {
        throw new WorkspaceError("Workspace is already owned by another active run in this worker process");
      }
      throw new WorkspaceError("Workspace lock process identity is ambiguous; operator cleanup is required");
    }

    let liveness: ProcessLiveness = "unknown";
    try {
      liveness = await this.#processLiveness(record.pid);
    } catch {
      liveness = "unknown";
    }
    if (liveness !== "dead") {
      const reason = liveness === "alive" ? "active" : "ambiguous";
      throw new WorkspaceError(`Workspace lock owner is ${reason}; operator cleanup may be required`);
    }

    await removeExactWorkspaceLock(lockPath, record, existing);
  }

  #currentTime(): number {
    const now = this.#now();
    if (!Number.isFinite(now) || now < 0) {
      throw new WorkspaceError("Workspace lock clock is invalid");
    }
    return now;
  }
}

function createWorkspaceLockRecord(
  kind: WorkspaceLockKind,
  target: Pick<
    WorkspaceLockRecord,
    | "workspaceKey"
    | "jobId"
    | "pid"
    | "hostname"
    | "acquiredAt"
    | "workspaceRoot"
    | "workspacePath"
  >,
): WorkspaceLockRecord {
  return {
    version: WORKSPACE_LOCK_VERSION,
    kind,
    ownerId: randomUUID(),
    workerInstanceId: WORKER_INSTANCE_ID,
    processStartedAt: PROCESS_STARTED_AT,
    ...target,
  };
}

async function writeExclusiveWorkspaceLock(
  lockPath: string,
  record: WorkspaceLockRecord,
): Promise<void> {
  const serialized = `${JSON.stringify(record)}\n`;
  if (Buffer.byteLength(serialized) > MAX_WORKSPACE_LOCK_BYTES) {
    throw new WorkspaceError("Workspace lock metadata exceeds its size limit");
  }

  const handle = await open(lockPath, "wx", 0o600);
  try {
    await handle.writeFile(serialized, { encoding: "utf8" });
    await handle.sync();
  } finally {
    await handle.close();
  }
}

async function readWorkspaceLock(lockPath: string): Promise<ReadWorkspaceLock> {
  try {
    const pathStats = await lstat(lockPath, { bigint: true });
    if (
      pathStats.isSymbolicLink() ||
      !pathStats.isFile() ||
      pathStats.size < 1n ||
      pathStats.size > BigInt(MAX_WORKSPACE_LOCK_BYTES) ||
      !hasStableFileIdentity(pathStats.dev, pathStats.ino)
    ) {
      throw new WorkspaceError("Workspace lock file type or size is invalid or ambiguous");
    }

    const flags = process.platform === "win32"
      ? fsConstants.O_RDONLY
      : fsConstants.O_RDONLY | fsConstants.O_NOFOLLOW;
    const handle = await open(lockPath, flags);
    try {
      const openedStats = await handle.stat({ bigint: true });
      if (
        !openedStats.isFile() ||
        openedStats.isSymbolicLink() ||
        !sameFileIdentity(pathStats.dev, pathStats.ino, openedStats.dev, openedStats.ino)
      ) {
        throw new WorkspaceError("Workspace lock changed while it was being inspected");
      }

      const content = Buffer.alloc(MAX_WORKSPACE_LOCK_BYTES + 1);
      const { bytesRead } = await handle.read(content, 0, content.length, 0);
      const finalStats = await handle.stat({ bigint: true });
      if (
        bytesRead < 1 ||
        bytesRead > MAX_WORKSPACE_LOCK_BYTES ||
        finalStats.size !== BigInt(bytesRead) ||
        finalStats.size !== pathStats.size ||
        finalStats.mtimeMs !== pathStats.mtimeMs ||
        !sameFileIdentity(pathStats.dev, pathStats.ino, finalStats.dev, finalStats.ino)
      ) {
        throw new WorkspaceError("Workspace lock changed while it was being inspected");
      }

      return {
        record: parseWorkspaceLockRecord(content.subarray(0, bytesRead).toString("utf8")),
        device: pathStats.dev,
        inode: pathStats.ino,
        modifiedAtRawMs: pathStats.mtimeMs,
        modifiedAtMs: Number(pathStats.mtimeMs),
        size: Number(pathStats.size),
      };
    } finally {
      await handle.close();
    }
  } catch (error) {
    if (error instanceof WorkspaceError) {
      throw error;
    }
    throw new WorkspaceError("Workspace lock metadata is unavailable or ambiguous");
  }
}

function parseWorkspaceLockRecord(serialized: string): WorkspaceLockRecord {
  let value: unknown;
  try {
    value = JSON.parse(serialized);
  } catch {
    throw new WorkspaceError("Workspace lock metadata is malformed; operator cleanup is required");
  }

  if (!isPlainRecord(value)) {
    throw new WorkspaceError("Workspace lock metadata is malformed; operator cleanup is required");
  }
  const expectedKeys = [
    "acquiredAt",
    "hostname",
    "jobId",
    "kind",
    "ownerId",
    "pid",
    "processStartedAt",
    "version",
    "workerInstanceId",
    "workspaceKey",
    "workspacePath",
    "workspaceRoot",
  ];
  if (JSON.stringify(Object.keys(value).sort()) !== JSON.stringify(expectedKeys)) {
    throw new WorkspaceError("Workspace lock metadata has unexpected fields; operator cleanup is required");
  }

  const {
    version,
    kind,
    ownerId,
    workerInstanceId,
    processStartedAt,
    workspaceKey,
    jobId,
    pid,
    hostname,
    acquiredAt,
    workspaceRoot,
    workspacePath,
  } = value;
  if (
    version !== WORKSPACE_LOCK_VERSION ||
    (kind !== "workspace-lock" && kind !== "workspace-lock-guard") ||
    !isUuid(ownerId) ||
    !isUuid(workerInstanceId) ||
    !isIsoTimestamp(processStartedAt) ||
    typeof workspaceKey !== "string" ||
    !SAFE_WORKSPACE_KEY.test(workspaceKey) ||
    typeof jobId !== "string" ||
    jobId.length < 1 ||
    jobId.length > 200 ||
    /[\u0000-\u001f\u007f]/u.test(jobId) ||
    typeof pid !== "number" ||
    !Number.isSafeInteger(pid) ||
    pid <= 0 ||
    pid > 0x7fffffff ||
    typeof hostname !== "string" ||
    normalizeHostname(hostname) !== hostname ||
    !isIsoTimestamp(acquiredAt) ||
    !isAbsoluteBoundedPath(workspaceRoot) ||
    !isAbsoluteBoundedPath(workspacePath)
  ) {
    throw new WorkspaceError("Workspace lock metadata is malformed; operator cleanup is required");
  }

  return {
    version,
    kind,
    ownerId,
    workerInstanceId,
    processStartedAt,
    workspaceKey,
    jobId,
    pid,
    hostname,
    acquiredAt,
    workspaceRoot,
    workspacePath,
  };
}

async function removeExactWorkspaceLock(
  lockPath: string,
  expected: WorkspaceLockRecord,
  priorRead?: ReadWorkspaceLock,
): Promise<void> {
  const current = await readWorkspaceLock(lockPath);
  if (
    !sameWorkspaceLockRecord(current.record, expected) ||
    (priorRead !== undefined && (
      current.device !== priorRead.device ||
      current.inode !== priorRead.inode ||
      current.modifiedAtRawMs !== priorRead.modifiedAtRawMs ||
      current.modifiedAtMs !== priorRead.modifiedAtMs ||
      current.size !== priorRead.size
    ))
  ) {
    throw new WorkspaceError("Workspace lock changed before removal; operator cleanup is required");
  }
  await unlink(lockPath);
}

function sameWorkspaceLockRecord(left: WorkspaceLockRecord, right: WorkspaceLockRecord): boolean {
  return left.version === right.version &&
    left.kind === right.kind &&
    left.ownerId === right.ownerId &&
    left.workerInstanceId === right.workerInstanceId &&
    left.processStartedAt === right.processStartedAt &&
    left.workspaceKey === right.workspaceKey &&
    left.jobId === right.jobId &&
    left.pid === right.pid &&
    left.hostname === right.hostname &&
    left.acquiredAt === right.acquiredAt &&
    samePath(left.workspaceRoot, right.workspaceRoot) &&
    samePath(left.workspacePath, right.workspacePath);
}

function isPlainRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}

function isUuid(value: unknown): value is string {
  return typeof value === "string" &&
    /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/iu.test(value);
}

function isIsoTimestamp(value: unknown): value is string {
  if (typeof value !== "string" || !/^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{3}Z$/u.test(value)) {
    return false;
  }
  const parsed = Date.parse(value);
  return Number.isFinite(parsed) && new Date(parsed).toISOString() === value;
}

function isAbsoluteBoundedPath(value: unknown): value is string {
  return typeof value === "string" &&
    value.length >= 1 &&
    value.length <= 32_767 &&
    !value.includes("\0") &&
    path.isAbsolute(value) &&
    samePath(value, path.resolve(value));
}

function isDirectChild(root: string, candidate: string): boolean {
  return samePath(path.dirname(candidate), root) && isContained(root, candidate);
}

function hasStableFileIdentity(device: bigint, inode: bigint): boolean {
  return device >= 0n && inode > 0n;
}

function sameFileIdentity(
  leftDevice: bigint,
  leftInode: bigint,
  rightDevice: bigint,
  rightInode: bigint,
): boolean {
  return hasStableFileIdentity(leftDevice, leftInode) &&
    hasStableFileIdentity(rightDevice, rightInode) &&
    leftDevice === rightDevice &&
    leftInode === rightInode;
}

function validateWorkspaceLockStaleAfterMs(value: number): number {
  if (
    !Number.isSafeInteger(value) ||
    value < MIN_WORKSPACE_LOCK_STALE_AFTER_MS ||
    value > MAX_WORKSPACE_LOCK_STALE_AFTER_MS
  ) {
    throw new WorkspaceError(
      `Workspace lock stale threshold must be ${MIN_WORKSPACE_LOCK_STALE_AFTER_MS} through ` +
      `${MAX_WORKSPACE_LOCK_STALE_AFTER_MS} milliseconds`,
    );
  }
  return value;
}

function normalizeHostname(value: string): string {
  const normalized = value.trim().toLowerCase();
  if (
    normalized.length < 1 ||
    normalized.length > 255 ||
    /[\u0000-\u0020\u007f]/u.test(normalized)
  ) {
    throw new WorkspaceError("Worker hostname cannot be represented safely in workspace lock metadata");
  }
  return normalized;
}

function processLiveness(pid: number): ProcessLiveness {
  try {
    process.kill(pid, 0);
    return "alive";
  } catch (error) {
    const code = (error as NodeJS.ErrnoException).code;
    return code === "ESRCH" ? "dead" : "unknown";
  }
}

function validatePublicationCanary(value: string): string {
  if (!/^symphony-publication-canary-v1-[A-Za-z0-9_-]{40,100}$/u.test(value)) {
    throw new WorkspaceError("Publication canary is missing or malformed");
  }
  return value;
}

function newPublicationScanBudget(): PublicationScanBudget {
  return {
    deadlineAt: Date.now() + STAGED_SCAN_TIMEOUT_MS,
    pathEntries: 0,
    diffMetadataBytes: 0,
    addedLines: 0,
    patchBytes: 0,
    commitMetadataBytes: 0,
  };
}

function scanCommandLimits(
  budget: PublicationScanBudget,
  outputLimitBytes: number,
): GitCommandLimits {
  const timeoutMs = budget.deadlineAt - Date.now();
  if (!Number.isSafeInteger(outputLimitBytes) || outputLimitBytes < 1 || timeoutMs < 1) {
    throw new WorkspaceError("Publication scan exhausted its aggregate time or output budget");
  }
  return { timeoutMs, outputLimitBytes };
}

function parsePublicationCommitChain(
  output: string,
  expectedBaseSha: string,
  expectedHeadSha: string,
): PublicationCommit[] {
  if (
    output === "" ||
    !output.endsWith("\n") ||
    output.includes("\0") ||
    output.includes("\uFFFD") ||
    Buffer.byteLength(output, "utf8") > MAX_PUBLICATION_COMMIT_LIST_BYTES ||
    /[\u0001-\u0008\u000b\u000c\u000e-\u001f\u007f]/u.test(output)
  ) {
    throw new WorkspaceError("Publication commit list is malformed or exceeds its limit");
  }
  const lines = output.slice(0, -1).split("\n").map((line) => line.replace(/\r$/u, ""));
  if (lines.length < 1 || lines.length > MAX_PUBLICATION_COMMITS) {
    throw new WorkspaceError("Publication commit count exceeds its limit");
  }
  const commits: PublicationCommit[] = [];
  const observed = new Set<string>();
  let expectedParent = expectedBaseSha.toLowerCase();
  for (const line of lines) {
    const tokens = line.split(" ");
    if (
      tokens.length !== 2 ||
      !tokens[0] ||
      !tokens[1] ||
      !/^(?:[a-f0-9]{40}|[a-f0-9]{64})$/iu.test(tokens[0]) ||
      !/^(?:[a-f0-9]{40}|[a-f0-9]{64})$/iu.test(tokens[1]) ||
      tokens[0].length !== tokens[1].length ||
      tokens[1].toLowerCase() !== expectedParent ||
      observed.has(tokens[0].toLowerCase())
    ) {
      throw new WorkspaceError("Publication commit history is not one bounded linear chain");
    }
    const entry = { commit: tokens[0].toLowerCase(), parent: tokens[1].toLowerCase() };
    observed.add(entry.commit);
    commits.push(entry);
    expectedParent = entry.commit;
  }
  if (commits.at(-1)?.commit !== expectedHeadSha.toLowerCase()) {
    throw new WorkspaceError("Publication commit history does not end at the scanned head");
  }
  return commits;
}

function assertSafePublicationCommit(
  rawCommit: string,
  expected: PublicationCommit,
  publicationCanary: string,
): void {
  const byteSize = Buffer.byteLength(rawCommit, "utf8");
  if (
    byteSize < 1 ||
    byteSize > MAX_PUBLICATION_COMMIT_OBJECT_BYTES ||
    rawCommit.includes("\0") ||
    rawCommit.includes("\uFFFD") ||
    /[\u0001-\u0008\u000b\u000c\u000e-\u001f\u007f]/u.test(rawCommit)
  ) {
    throw new WorkspaceError("Publication commit metadata is malformed or exceeds its limit");
  }
  const separator = rawCommit.indexOf("\n\n");
  if (separator < 1) {
    throw new WorkspaceError("Publication commit metadata is malformed or exceeds its limit");
  }
  const headerLines = rawCommit.slice(0, separator).split("\n");
  const headers = new Map<string, string[]>();
  let previousHeader: string | undefined;
  for (const line of headerLines) {
    if (line.startsWith(" ")) {
      if (!previousHeader) {
        throw new WorkspaceError("Publication commit metadata contains an invalid continuation");
      }
      continue;
    }
    const match = line.match(/^([a-z][a-z0-9-]*) (.+)$/u);
    if (!match?.[1] || match[2] === undefined) {
      throw new WorkspaceError("Publication commit metadata contains an invalid header");
    }
    previousHeader = match[1];
    headers.set(match[1], [...(headers.get(match[1]) ?? []), match[2]]);
  }
  const tree = headers.get("tree");
  const parents = headers.get("parent");
  const authors = headers.get("author");
  const committers = headers.get("committer");
  if (
    tree?.length !== 1 ||
    !/^(?:[a-f0-9]{40}|[a-f0-9]{64})$/iu.test(tree[0] ?? "") ||
    parents?.length !== 1 ||
    parents[0]?.toLowerCase() !== expected.parent ||
    authors?.length !== 1 ||
    committers?.length !== 1 ||
    !validCommitIdentity(authors[0] ?? "") ||
    !validCommitIdentity(committers[0] ?? "") ||
    headers.has("encoding")
  ) {
    throw new WorkspaceError("Publication commit metadata does not match the bounded commit chain");
  }
  const detection = detectPublicationCredential(rawCommit, publicationCanary);
  if (detection) {
    throw new WorkspaceError(`Commit metadata contains prohibited ${detection} material`);
  }
}

function validCommitIdentity(value: string): boolean {
  return /^.+ <[^<>\r\n]*> -?\d+ [+-]\d{4}$/u.test(value);
}

async function assertPublicationMetadataAbsent(
  prohibitedPaths: ReadonlyArray<{ candidate: string; kind: string }>,
): Promise<void> {
  const parents = new Set(prohibitedPaths.map(({ candidate }) => path.dirname(candidate)));
  for (const parent of parents) {
    try {
      const parentStat = await lstat(parent);
      if (!parentStat.isDirectory() || parentStat.isSymbolicLink()) {
        throw new WorkspaceError("Publication Git metadata uses an unsupported indirection");
      }
    } catch (error) {
      if ((error as NodeJS.ErrnoException).code !== "ENOENT") {
        throw error instanceof WorkspaceError
          ? error
          : new WorkspaceError("Publication Git metadata could not be validated");
      }
    }
  }
  for (const { candidate, kind } of prohibitedPaths) {
    try {
      await lstat(candidate);
      throw new WorkspaceError(`Publication repository contains prohibited ${kind}`);
    } catch (error) {
      if ((error as NodeJS.ErrnoException).code !== "ENOENT") {
        throw error instanceof WorkspaceError
          ? error
          : new WorkspaceError("Publication Git metadata could not be validated");
      }
    }
  }
}

function parseStagedPaths(output: string): string[] {
  if (output === "") {
    return [];
  }
  if (
    !output.endsWith("\0") ||
    output.includes("\uFFFD") ||
    Buffer.byteLength(output, "utf8") > MAX_STAGED_PATH_LIST_BYTES
  ) {
    throw new WorkspaceError("Staged path list is malformed or exceeds its limit");
  }
  const entries = output.slice(0, -1).split("\0");
  if (entries.length > MAX_STAGED_PATHS || entries.some((entry) => !isSafeStagedPath(entry))) {
    throw new WorkspaceError("Staged path list is malformed or exceeds its limit");
  }
  if (new Set(entries).size !== entries.length) {
    throw new WorkspaceError("Staged path list contains ambiguous duplicate entries");
  }
  return entries;
}

function isSafeStagedPath(value: string): boolean {
  if (
    value.length === 0 ||
    Buffer.byteLength(value, "utf8") > MAX_STAGED_PATH_BYTES ||
    path.isAbsolute(value) ||
    path.posix.isAbsolute(value)
  ) {
    return false;
  }
  const segments = value.split("/");
  return segments.every((segment) => segment !== "" && segment !== "." && segment !== "..");
}

function parseStagedNumstat(output: string, expectedPaths: string[]): number {
  if (
    output === "" ||
    !output.endsWith("\0") ||
    output.includes("\uFFFD") ||
    Buffer.byteLength(output, "utf8") > MAX_STAGED_PATH_LIST_BYTES
  ) {
    throw new WorkspaceError("Staged content statistics are malformed or exceed their limit");
  }
  const expected = new Set(expectedPaths);
  const observed = new Set<string>();
  let addedLines = 0;
  for (const entry of output.slice(0, -1).split("\0")) {
    const firstTab = entry.indexOf("\t");
    const secondTab = firstTab < 0 ? -1 : entry.indexOf("\t", firstTab + 1);
    if (firstTab < 1 || secondTab < firstTab + 2) {
      throw new WorkspaceError("Staged content statistics are ambiguous");
    }
    const added = entry.slice(0, firstTab);
    const deleted = entry.slice(firstTab + 1, secondTab);
    const stagedPath = entry.slice(secondTab + 1);
    if (!expected.has(stagedPath) || observed.has(stagedPath)) {
      throw new WorkspaceError("Staged content statistics do not match the staged path list");
    }
    observed.add(stagedPath);
    if (added === "-" || deleted === "-") {
      if (added !== "-" || deleted !== "-") {
        throw new WorkspaceError("Staged binary content statistics are ambiguous");
      }
      throw new WorkspaceError("Staged binary added content cannot pass the publication scan");
    }
    if (!/^\d+$/u.test(added) || !/^\d+$/u.test(deleted)) {
      throw new WorkspaceError("Staged content statistics are malformed");
    }
    const count = Number(added);
    const deletedCount = Number(deleted);
    if (
      !Number.isSafeInteger(count) ||
      count < 0 ||
      !Number.isSafeInteger(deletedCount) ||
      deletedCount < 0 ||
      addedLines + count > MAX_STAGED_ADDED_LINES
    ) {
      throw new WorkspaceError("Staged added content exceeds its line limit");
    }
    addedLines += count;
  }
  if (observed.size !== expected.size) {
    throw new WorkspaceError("Staged content statistics are incomplete");
  }
  return addedLines;
}

function extractStagedAddedContent(patch: string, expectedAddedLines: number): string {
  if (
    Buffer.byteLength(patch, "utf8") > MAX_STAGED_DIFF_BYTES ||
    patch.includes("\0") ||
    patch.includes("\uFFFD") ||
    /[\u0001-\u0008\u000b\u000c\u000e-\u001f\u007f]/u.test(patch) ||
    /^(?:Binary files .+ differ|GIT binary patch)$/mu.test(patch)
  ) {
    throw new WorkspaceError("Staged diff is binary, malformed, or exceeds its scan limit");
  }

  const lines = patch.split("\n");
  const additions: string[] = [];
  let index = 0;
  while (index < lines.length) {
    const line = lines[index]!;
    if (!line.startsWith("@@")) {
      index += 1;
      continue;
    }
    const header = line.match(/^@@ -\d+(?:,(\d+))? \+\d+(?:,(\d+))? @@(?: .*)?\r?$/u);
    if (!header) {
      throw new WorkspaceError("Staged diff contains an unsupported or ambiguous hunk");
    }
    let oldRemaining = header[1] === undefined ? 1 : parseBoundedDiffCount(header[1]);
    let newRemaining = header[2] === undefined ? 1 : parseBoundedDiffCount(header[2]);
    index += 1;
    while (oldRemaining > 0 || newRemaining > 0) {
      const contentLine = lines[index];
      if (contentLine === undefined) {
        throw new WorkspaceError("Staged diff ended inside a hunk");
      }
      const prefix = contentLine[0];
      if (prefix === "+" && newRemaining > 0) {
        additions.push(contentLine.slice(1));
        newRemaining -= 1;
      } else if (prefix === "-" && oldRemaining > 0) {
        oldRemaining -= 1;
      } else if (prefix === " " && oldRemaining > 0 && newRemaining > 0) {
        oldRemaining -= 1;
        newRemaining -= 1;
      } else if (contentLine === "\\ No newline at end of file\r") {
        // This marker does not consume an old or new content line.
      } else if (contentLine === "\\ No newline at end of file") {
        // This marker does not consume an old or new content line.
      } else {
        throw new WorkspaceError("Staged diff hunk content is malformed or ambiguous");
      }
      index += 1;
    }
  }

  if (additions.length !== expectedAddedLines) {
    throw new WorkspaceError("Staged diff additions do not match the bounded content statistics");
  }
  return additions.join("\n");
}

function parseBoundedDiffCount(value: string): number {
  const parsed = Number(value);
  if (!Number.isSafeInteger(parsed) || parsed < 0 || parsed > MAX_STAGED_ADDED_LINES) {
    throw new WorkspaceError("Staged diff hunk count exceeds its limit");
  }
  return parsed;
}

function detectPublicationCredential(content: string, publicationCanary: string): string | undefined {
  if (content.includes(publicationCanary)) {
    return "publication canary";
  }
  if (PRIVATE_KEY_MATERIAL.test(content)) {
    return "private-key";
  }
  if (SYMPHONY_WORKER_CREDENTIAL.test(content) || WELL_KNOWN_CREDENTIAL.test(content)) {
    return "provider-token";
  }
  if (JWT_CREDENTIAL.test(content)) {
    return "JWT credential";
  }
  if (CREDENTIAL_BEARING_URL.test(content) || SENSITIVE_URL_QUERY.test(content)) {
    return "credential-bearing URL";
  }
  if (AUTHORIZATION_CREDENTIAL.test(content)) {
    return "Authorization credential";
  }
  if (LABELED_PROVIDER_CREDENTIAL.test(content)) {
    return "provider credential";
  }
  return undefined;
}

async function writeCredentialResponder(stateRoot: string, askPassProgramPath: string): Promise<void> {
  const responderRoot = path.join(stateRoot, "git-credential-responder");
  await mkdir(responderRoot, { recursive: true, mode: 0o700 });
  await Promise.all([
    writeFile(askPassProgramPath, ASKPASS_PROGRAM, { encoding: "utf8", mode: 0o600 }),
    writeFile(path.join(stateRoot, "gitconfig"), "", { encoding: "utf8", mode: 0o600 }),
  ]);
}

function credentialEnvironment(
  baseEnvironment: NodeJS.ProcessEnv,
  askPassPath: string,
  credential: RepositoryCredential,
  repositoryUrl: string,
): NodeJS.ProcessEnv {
  assertUsableCredential(credential);
  return {
    ...baseEnvironment,
    LANG: "C",
    LC_ALL: "C",
    GIT_ASKPASS: process.execPath,
    GIT_ASKPASS_REQUIRE: "force",
    NODE_OPTIONS: `--require=${JSON.stringify(askPassPath)}`,
    SYMPHONY_GIT_ASKPASS_MODE: "1",
    [GIT_CREDENTIAL_USERNAME_ENV]: credential.username,
    [GIT_CREDENTIAL_PASSWORD_ENV]: credential.password,
    [GIT_CREDENTIAL_REPOSITORY_ENV]: repositoryUrl,
  };
}

function assertUsableCredential(credential: RepositoryCredential): void {
  if (
    credential.username !== GITHUB_CREDENTIAL_USERNAME ||
    !/^[\x21-\x7e]{1,4096}$/u.test(credential.password) ||
    !Number.isFinite(Date.parse(credential.expiresAt)) ||
    Date.parse(credential.expiresAt) - Date.now() < MINIMUM_GIT_CREDENTIAL_VALIDITY_MS
  ) {
    throw new WorkspaceError("Repository credential is malformed or too close to expiry");
  }
}

function credentialedGitConfiguration(repositoryUrl: string): string[] {
  const scopedHttp = `http.${repositoryUrl}`;
  return [
    "-c",
    "credential.useHttpPath=false",
    "-c",
    `credential.username=${GITHUB_CREDENTIAL_USERNAME}`,
    "-c",
    "credential.interactive=never",
    "-c",
    "protocol.allow=never",
    "-c",
    "protocol.https.allow=always",
    "-c",
    "http.proxy=",
    "-c",
    "http.sslVerify=true",
    "-c",
    "http.followRedirects=false",
    "-c",
    "http.extraHeader=",
    "-c",
    "http.cookieFile=",
    "-c",
    `${scopedHttp}.proxy=`,
    "-c",
    `${scopedHttp}.sslVerify=true`,
    "-c",
    `${scopedHttp}.followRedirects=false`,
    "-c",
    `${scopedHttp}.extraHeader=`,
    "-c",
    `${scopedHttp}.cookieFile=`,
    "-c",
    `${scopedHttp}.curloptResolve=`,
    "-c",
    `remote.origin.url=${repositoryUrl}`,
    "-c",
    `remote.origin.pushurl=${repositoryUrl}`,
    "-c",
    "remote.origin.proxy=",
    "-c",
    `url.${repositoryUrl}.insteadOf=${repositoryUrl}`,
    "-c",
    `url.${repositoryUrl}.pushInsteadOf=${repositoryUrl}`,
    "-c",
    "gc.auto=0",
    "-c",
    "maintenance.auto=false",
  ];
}

function assertRemoteHead(output: string, branch: string, expectedHeadSha: string): void {
  const lines = output.trim().split(/\r?\n/u).filter(Boolean);
  const match = lines.length === 1
    ? lines[0]?.match(/^([a-f0-9]{40}|[a-f0-9]{64})\t(.+)$/iu)
    : undefined;
  if (
    !match?.[1] ||
    match[1].toLowerCase() !== expectedHeadSha.toLowerCase() ||
    match[2] !== `refs/heads/${branch}`
  ) {
    throw new WorkspaceError("Remote branch head could not be verified after push");
  }
}

function validateAssignment(job: JobAssignment, allowedRepositories: Set<string>): string {
  if (
    !SAFE_WORKSPACE_KEY.test(job.workspaceKey) ||
    job.workspaceKey === "." ||
    job.workspaceKey === ".." ||
    job.workspaceKey.endsWith(".") ||
    WINDOWS_RESERVED_NAME.test(job.workspaceKey)
  ) {
    throw new WorkspaceError("Invalid workspace key");
  }

  if (!SAFE_BRANCH.test(job.branch) || job.branch.includes("..") || job.branch.endsWith("/")) {
    throw new WorkspaceError("Worker may create only safe codex/* branches");
  }

  if (!job.repository.defaultBranch.trim() || job.repository.defaultBranch.startsWith("-")) {
    throw new WorkspaceError("Invalid default branch");
  }

  const repository = repositoryFromCloneUrl(job.repository.cloneUrl);
  if (!allowedRepositories.has(repository)) {
    throw new WorkspaceError(`Repository ${repository} is not in this worker's allowlist`);
  }
  return repository;
}

function repositoryFromCloneUrl(value: string): string {
  let cloneUrl: URL;
  try {
    cloneUrl = new URL(value);
  } catch {
    throw new WorkspaceError("Repository clone URL must be absolute");
  }

  if (
    cloneUrl.protocol !== "https:" ||
    cloneUrl.hostname.toLowerCase() !== "github.com" ||
    cloneUrl.port !== "" ||
    cloneUrl.username !== "" ||
    cloneUrl.password !== "" ||
    cloneUrl.search !== "" ||
    cloneUrl.hash !== ""
  ) {
    throw new WorkspaceError("Repository clone URL must be credential-free HTTPS on github.com");
  }

  const match = cloneUrl.pathname.match(/^\/([A-Za-z0-9_.-]+)\/([A-Za-z0-9_.-]+?)(?:\.git)?\/?$/);
  if (!match?.[1] || !match[2]) {
    throw new WorkspaceError("Repository clone URL must identify one GitHub owner/repository");
  }
  return `${match[1]}/${match[2]}`.toLowerCase();
}

function canonicalGitHubRepositoryUrl(repository: string): string {
  if (!/^[a-z0-9][a-z0-9_.-]*\/[a-z0-9][a-z0-9_.-]*$/u.test(repository)) {
    throw new WorkspaceError("Canonical GitHub repository identity is malformed");
  }
  return `https://github.com/${repository}.git`;
}

function isContained(root: string, candidate: string): boolean {
  const relative = path.relative(root, candidate);
  return relative !== "" && !relative.startsWith(`..${path.sep}`) && relative !== ".." && !path.isAbsolute(relative);
}

function samePath(left: string, right: string): boolean {
  const resolvedLeft = path.resolve(left);
  const resolvedRight = path.resolve(right);
  return process.platform === "win32"
    ? resolvedLeft.toLowerCase() === resolvedRight.toLowerCase()
    : resolvedLeft === resolvedRight;
}

function isUnsafeLocalGitConfigKey(value: string): boolean {
  const key = value.trim().toLowerCase();
  return key === "core.attributesfile" ||
    key === "core.askpass" ||
    key === "core.fsmonitor" ||
    key === "core.gitproxy" ||
    key === "core.hookspath" ||
    key === "core.sshcommand" ||
    key === "diff.external" ||
    key === "http.extraheader" ||
    key === "http.cookiefile" ||
    key === "http.proxy" ||
    key === "http.sslcert" ||
    key === "http.sslkey" ||
    key.startsWith("alias.") ||
    (key.startsWith("credential.") && key !== "credential.helper") ||
    key.startsWith("filter.") ||
    key.startsWith("include.") ||
    key.startsWith("includeif.") ||
    /^diff\..+\.command$/u.test(key) ||
    /^remote\..+\.(?:mirror|proxy|pushurl|receivepack|uploadpack)$/u.test(key) ||
    /^submodule\..+\.update$/u.test(key) ||
    /^url\..+\.(?:insteadof|pushinsteadof)$/u.test(key);
}

function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}

async function exists(candidate: string): Promise<boolean> {
  try {
    await stat(candidate);
    return true;
  } catch (error) {
    if ((error as NodeJS.ErrnoException).code === "ENOENT") {
      return false;
    }
    throw error;
  }
}

export async function runCommand(
  command: string,
  args: string[],
  options: RunCommandOptions = {},
): Promise<string> {
  if (options.signal?.aborted) {
    throw options.signal.reason instanceof Error
      ? options.signal.reason
      : new WorkspaceError(`${command} canceled`);
  }

  return new Promise((resolve, reject) => {
    const child = spawn(command, args, {
      detached: process.platform !== "win32",
      shell: false,
      windowsHide: true,
      stdio: ["ignore", "pipe", "pipe"],
      ...(options.env ? { env: options.env } : {}),
    });
    let stdout = "";
    let outputBytes = 0;
    let closed = false;
    let failure: Error | undefined;
    let treeTermination: Promise<void> | undefined;
    const timeoutMs = options.timeoutMs ?? DEFAULT_GIT_TIMEOUT_MS;
    const outputLimitBytes = options.outputLimitBytes ?? DEFAULT_OUTPUT_LIMIT_BYTES;

    const cleanup = (): void => {
      clearTimeout(timeout);
      options.signal?.removeEventListener("abort", abort);
    };
    const beginFailure = (error: unknown): void => {
      if (failure || closed) {
        return;
      }
      failure = error instanceof Error ? error : new WorkspaceError(String(error));
      clearTimeout(timeout);
      options.signal?.removeEventListener("abort", abort);
      treeTermination = terminateProcessTree(child.pid, () => child.kill("SIGKILL"));
    };
    const abort = (): void => beginFailure(
      options.signal?.reason instanceof Error ? options.signal.reason : new WorkspaceError(`${command} canceled`),
    );
    const recordOutput = (chunk: string, retain: boolean): void => {
      if (failure || closed) {
        return;
      }
      outputBytes += Buffer.byteLength(chunk);
      if (outputBytes > outputLimitBytes) {
        beginFailure(new WorkspaceError(`${command} exceeded its output limit`));
      } else if (retain) {
        stdout += chunk;
      }
    };
    const timeout = setTimeout(
      () => beginFailure(new WorkspaceError(`${command} timed out after ${timeoutMs}ms`)),
      timeoutMs,
    );
    timeout.unref();

    child.stdout.setEncoding("utf8");
    child.stderr.setEncoding("utf8");
    child.stdout.on("data", (chunk: string) => {
      recordOutput(chunk, true);
    });
    child.stderr.on("data", (chunk: string) => {
      recordOutput(chunk, false);
    });
    child.once("error", beginFailure);
    child.once("close", (code) => {
      if (closed) {
        return;
      }
      closed = true;
      const settle = (): void => {
        cleanup();
        if (failure) {
          reject(failure);
        } else if (code === 0) {
          resolve(stdout);
        } else {
          reject(new WorkspaceError(`${command} exited ${String(code)}`));
        }
      };
      if (treeTermination) {
        void treeTermination.then(settle);
      } else {
        settle();
      }
    });
    options.signal?.addEventListener("abort", abort, { once: true });
  });
}

function terminateProcessTree(pid: number | undefined, killChild: () => boolean): Promise<void> {
  if (pid === undefined) {
    return Promise.resolve();
  }
  if (process.platform !== "win32") {
    try {
      process.kill(-pid, "SIGKILL");
    } catch {
      try {
        killChild();
      } catch {
        // The child close/error events remain authoritative.
      }
    }
    return Promise.resolve();
  }

  return new Promise((resolve) => {
    let settled = false;
    const finish = (): void => {
      if (settled) {
        return;
      }
      settled = true;
      clearTimeout(timeout);
      resolve();
    };
    const fallback = (): void => {
      try {
        killChild();
      } catch {
        // The child close/error events remain authoritative.
      }
    };
    const killer = spawn("C:\\Windows\\System32\\taskkill.exe", ["/pid", String(pid), "/t", "/f"], {
      shell: false,
      windowsHide: true,
      stdio: "ignore",
    });
    const timeout = setTimeout(() => {
      fallback();
      try {
        killer.kill("SIGKILL");
      } catch {
        // The bounded fallback below is sufficient.
      }
      finish();
    }, 5_000);
    timeout.unref();
    killer.once("error", () => {
      fallback();
      finish();
    });
    killer.once("close", (code) => {
      if (code !== 0) {
        fallback();
      }
      finish();
    });
  });
}

export function gitEnvironment(env: NodeJS.ProcessEnv, stateRoot: string): NodeJS.ProcessEnv {
  const names = [
    "COMSPEC",
    "LANG",
    "LC_ALL",
    "NoDefaultCurrentDirectoryInExePath",
    "PATH",
    "PATHEXT",
    "SSL_CERT_DIR",
    "SSL_CERT_FILE",
    "SystemRoot",
    "TEMP",
    "TMP",
    "TMPDIR",
    "WINDIR",
  ];
  const selected = Object.fromEntries(names.flatMap((name) => (env[name] === undefined ? [] : [[name, env[name]]])));
  const isolatedHome = path.resolve(stateRoot, "git-home");

  return {
    ...selected,
    GCM_INTERACTIVE: "Never",
    GIT_ALLOW_PROTOCOL: "https",
    GIT_CONFIG_GLOBAL: path.resolve(stateRoot, "gitconfig"),
    GIT_CONFIG_NOSYSTEM: "1",
    GIT_NO_REPLACE_OBJECTS: "1",
    GIT_PROTOCOL_FROM_USER: "0",
    GIT_TERMINAL_PROMPT: "0",
    HOME: isolatedHome,
    USERPROFILE: isolatedHome,
  };
}
