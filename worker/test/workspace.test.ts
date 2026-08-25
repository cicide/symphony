import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { createHash, randomUUID } from "node:crypto";
import {
  access,
  link,
  lstat,
  mkdtemp,
  mkdir,
  readFile,
  realpath,
  rm,
  symlink,
  utimes,
  writeFile,
} from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import test from "node:test";

import type { JobAssignment } from "../src/types.js";
import { gitEnvironment, runCommand, WorkspaceError, WorkspaceManager } from "../src/workspace.js";

const baseJob: JobAssignment = {
  id: "job-1",
  prompt: "Run tests",
  workspaceKey: "routeplanner-service-job-1",
  branch: "codex/routeplanner-job-1",
  repository: {
    cloneUrl: "https://github.com/example/routeplanner.git",
    defaultBranch: "main",
    baseSha: "a".repeat(40),
  },
  codex: { networkAccess: false },
  coordinationMessages: [],
};

const testCredentialProvider = async (purpose: "fetch" | "push") => ({
  username: "x-access-token",
  password: `github-test-${purpose}-credential`,
  expiresAt: new Date(Date.now() + 5 * 60_000).toISOString(),
});

const TEST_LOCK_STALE_AFTER_MS = 30_000;
const TEST_GIT_EXECUTABLE = process.platform === "win32"
  ? "C:\\Program Files\\Git\\cmd\\git.exe"
  : "/usr/bin/git";
const TEST_PUBLICATION_CANARY = [
  "symphony-publication-canary-v1",
  "0123456789abcdefghijklmnopqrstuvwxyzABCDEFG",
].join("-");

type TestWorkspaceLockRecord = {
  version: 1;
  kind: "workspace-lock" | "workspace-lock-guard";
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

test("derives a contained workspace and invokes git without a shell", async () => {
  const root = await mkdtemp(path.join(os.tmpdir(), "symphony-worker-"));
  const fetchCanary = "github-fetch-canary-never-in-argv-or-files";
  const stateRoot = path.join(root, "state with spaces");
  const credentialPurposes: string[] = [];
  let credentialEnvironmentForTest: NodeJS.ProcessEnv | undefined;
  const calls: Array<{ command: string; args: string[]; credential?: string }> = [];
  const manager = new WorkspaceManager({
    gitExecutable: TEST_GIT_EXECUTABLE,
    root,
    stateRoot,
    allowedRepositories: ["example/routeplanner"],
    publicationCanary: TEST_PUBLICATION_CANARY,
    runCommand: async (command, args, options) => {
      calls.push({
        command,
        args,
        ...(options?.env?.SYMPHONY_GIT_ASKPASS_PASSWORD
          ? { credential: options.env.SYMPHONY_GIT_ASKPASS_PASSWORD }
          : {}),
      });
      if (options?.env?.SYMPHONY_GIT_ASKPASS_PASSWORD) {
        credentialEnvironmentForTest = options?.env;
      }
      if (args.includes("init") && args.includes("--template=")) {
        await mkdir(path.join(args.at(-1)!, ".git", "objects"), { recursive: true });
      }
      if (args.includes("--git-common-dir")) {
        return ".git\n";
      }
      if (args.includes("get-url")) {
        return `${baseJob.repository.cloneUrl}\n`;
      }
      if (args.includes(`${baseJob.repository.baseSha}^{commit}`)) {
        return `${baseJob.repository.baseSha}\n`;
      }
      if (args.includes("refs/symphony/fetched-default^{commit}")) {
        return `${baseJob.repository.baseSha}\n`;
      }
      if (args.includes("HEAD^{commit}")) {
        return `${baseJob.repository.baseSha}\n`;
      }
      if (args.includes("--name-only")) {
        return "core.repositoryformatversion\0remote.origin.url\0";
      }
      if (args.includes("--null") && args.includes("--list")) {
        return "core.repositoryformatversion\n0\0remote.origin.url\nhttps://github.com/example/routeplanner.git\0";
      }
      return "";
    },
  });
  const credentialProvider = async (purpose: "fetch" | "push") => {
    credentialPurposes.push(purpose);
    return {
      username: "x-access-token",
      password: fetchCanary,
      expiresAt: new Date(Date.now() + 5 * 60_000).toISOString(),
    };
  };

  try {
    const workspace = await manager.prepare(baseJob, credentialProvider);
    assert.equal(workspace.path, await realpath(path.join(root, baseJob.workspaceKey)));
    assert.equal(workspace.repository, "example/routeplanner");
    assert.equal(workspace.baseSha, baseJob.repository.baseSha);
    const fetch = calls.find((call) => call.args.includes("fetch"));
    const workspaceInit = calls.find((call) => call.args.includes("--template="));
    assert.equal(fetch?.command, TEST_GIT_EXECUTABLE);
    assert.ok(fetch?.args.includes("credential.helper="));
    assert.ok(fetch?.args.some((arg) => arg.startsWith("core.hooksPath=")));
    assert.ok(fetch?.args.some((arg) => arg.startsWith("--git-dir=") && !arg.includes(".git")));
    assert.equal(fetch?.credential, fetchCanary);
    assert.ok(workspaceInit?.args.includes("init"));
    assert.equal(workspaceInit?.credential, undefined);
    assert.deepEqual(credentialPurposes, ["fetch"]);
    assert.equal(calls.some((call) => call.args.includes("clone")), false);
    assert.ok(calls.filter((call) => call.credential !== undefined).every((call) => call.args.includes("fetch")));
    assert.ok(calls.every((call) => !call.args.some((arg) => arg.includes(fetchCanary))));
    assert.doesNotMatch(baseJob.repository.cloneUrl, new RegExp(fetchCanary));
    assert.deepEqual(fetch?.args.slice(fetch.args.indexOf("fetch"), fetch.args.indexOf("fetch") + 7), [
      "fetch",
      "--no-tags",
      "--no-write-fetch-head",
      "--force",
      "--",
      "https://github.com/example/routeplanner.git",
      `+refs/heads/${baseJob.repository.defaultBranch}:refs/symphony/fetched-default`,
    ]);
    const responder = await readFile(
      path.join(stateRoot, "git-credential-responder", "git-askpass.cjs"),
      "utf8",
    );
    assert.ok(!responder.includes(fetchCanary));
    assert.equal(await readFile(path.join(stateRoot, "gitconfig"), "utf8"), "");
    const responderEnvironment = credentialEnvironmentForTest;
    assert.ok(responderEnvironment);
    assert.ok(Object.entries(responderEnvironment).every(([name, value]) => (
      name === "SYMPHONY_GIT_ASKPASS_PASSWORD" || !String(value).includes(fetchCanary)
    )));
    assert.equal(responderEnvironment.SYMPHONY_GIT_ASKPASS_PASSWORD, fetchCanary);
    assert.equal(responderEnvironment.GIT_NO_REPLACE_OBJECTS, "1");
    assert.equal(
      responderEnvironment.SYMPHONY_GIT_ASKPASS_REPOSITORY_URL,
      "https://github.com/example/routeplanner.git",
    );
    assert.equal(
      await runCommand(
        process.execPath,
        ["Username for 'https://github.com':"],
        { env: responderEnvironment, timeoutMs: 2_000 },
      ).catch(() => { throw new Error("GitHub username ASKPASS prompt was rejected"); }),
      "x-access-token\n",
    );
    assert.equal(
      await runCommand(
        process.execPath,
        ["Password for 'https://x-access-token@github.com':"],
        { env: responderEnvironment, timeoutMs: 2_000 },
      ).catch(() => { throw new Error("GitHub password ASKPASS prompt was rejected"); }),
      `${fetchCanary}\n`,
    );
    assert.equal(
      await runCommand(
        process.execPath,
        ["Password for 'https://x-access-token@github.com/example/routeplanner.git': "],
        { env: responderEnvironment, timeoutMs: 2_000 },
      ),
      `${fetchCanary}\n`,
    );
    for (const unsafePrompt of [
      "Username for 'http://github.com':",
      "Password for 'https://x-access-token@evil.example':",
      "Password for 'https://x-access-token@github.com.evil.example':",
      "Password for 'https://oauth2@github.com':",
      "Password for 'https://x-access-token@github.com/other/repository.git':",
      "Password for 'https://x-access-token@github.com/example/routeplanner.git?redirect=evil':",
    ]) {
      await assert.rejects(
        () => runCommand(process.execPath, [unsafePrompt], {
          env: responderEnvironment,
          timeoutMs: 2_000,
        }),
        /exited 1/,
      );
    }
    const filledCredential = await gitCredentialFill(responderEnvironment).catch(() => {
      throw new Error("Git credential fill could not use the pinned GitHub ASKPASS responder");
    });
    assert.match(filledCredential, /username=x-access-token/);
    assert.match(filledCredential, new RegExp(`password=${fetchCanary}`));
    await assert.rejects(
      () => runCommand(process.execPath, ["-e", "process.exit(2)"], {
        env: responderEnvironment,
        timeoutMs: 2_000,
      }),
      (error: unknown) => {
        assert.doesNotMatch(String(error), new RegExp(fetchCanary));
        return true;
      },
    );
    await workspace.release();
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});

test("strips inherited proxy and Git config injection variables from Git children", () => {
  const environment = gitEnvironment({
    PATH: process.env.PATH,
    HTTPS_PROXY: "https://proxy.attacker.invalid:8443",
    HTTP_PROXY: "http://proxy.attacker.invalid:8080",
    ALL_PROXY: "socks5://proxy.attacker.invalid:1080",
    NO_PROXY: "github.com",
    GIT_CONFIG: "attacker-config",
    GIT_CONFIG_COUNT: "1",
    GIT_CONFIG_KEY_0: "url.https://attacker.invalid/.insteadOf",
    GIT_CONFIG_VALUE_0: "https://github.com/",
    GIT_CONFIG_PARAMETERS: "'http.proxy'='https://proxy.attacker.invalid'",
    GIT_PROXY_COMMAND: "attacker-proxy-command",
  }, "worker-state");

  for (const name of [
    "HTTPS_PROXY",
    "HTTP_PROXY",
    "ALL_PROXY",
    "NO_PROXY",
    "GIT_CONFIG",
    "GIT_CONFIG_COUNT",
    "GIT_CONFIG_KEY_0",
    "GIT_CONFIG_VALUE_0",
    "GIT_CONFIG_PARAMETERS",
    "GIT_PROXY_COMMAND",
  ]) {
    assert.equal(environment[name], undefined);
  }
  assert.equal(environment.GIT_CONFIG_NOSYSTEM, "1");
  assert.equal(environment.GIT_ALLOW_PROTOCOL, "https");
  assert.equal(environment.GIT_NO_REPLACE_OBJECTS, "1");
  const noCurrentDirectory = gitEnvironment({
    NoDefaultCurrentDirectoryInExePath: "1",
  }, "worker-state");
  assert.equal(noCurrentDirectory.NoDefaultCurrentDirectoryInExePath, "1");
});

test("rejects an NTFS junction before any trusted post-Codex Git traversal or credential request", {
  skip: process.platform !== "win32" ? "Windows junction boundary" : false,
}, async () => {
  const root = await mkdtemp(path.join(os.tmpdir(), "symphony-worktree-junction-"));
  const workspaceRoot = path.join(root, "workspaces");
  const stateRoot = path.join(root, "state");
  const workspacePath = path.join(workspaceRoot, baseJob.workspaceKey);
  const protectedRoot = path.join(stateRoot, "protected");
  const gitObjects = path.join(workspacePath, ".git", "objects");
  await Promise.all([
    mkdir(gitObjects, { recursive: true }),
    mkdir(protectedRoot, { recursive: true }),
  ]);
  const protectedFile = path.join(protectedRoot, "worker-auth-canary.txt");
  await writeFile(protectedFile, "must-never-enter-git-objects", "utf8");
  await symlink(protectedRoot, path.join(workspacePath, "model-created-junction"), "junction");
  let gitCalls = 0;
  let credentialCalls = 0;
  const manager = new WorkspaceManager({
    gitExecutable: TEST_GIT_EXECUTABLE,
    root: workspaceRoot,
    stateRoot,
    allowedRepositories: ["example/routeplanner"],
    publicationCanary: TEST_PUBLICATION_CANARY,
    runCommand: async () => {
      gitCalls += 1;
      throw new Error("Git must not run before the no-follow worktree scan");
    },
  });
  try {
    await assert.rejects(
      () => manager.finalize({
        path: workspacePath,
        jobId: baseJob.id,
        workspaceKey: baseJob.workspaceKey,
        branch: baseJob.branch,
        repository: "example/routeplanner",
        baseSha: baseJob.repository.baseSha,
        gitConfigDigest: "not-reached",
        release: async () => undefined,
      }, baseJob, async () => {
        credentialCalls += 1;
        return await testCredentialProvider("push");
      }),
      /symbolic link|junction|reparse point/u,
    );
    assert.equal(gitCalls, 0);
    assert.equal(credentialCalls, 0);
    await assert.rejects(() => access(path.join(gitObjects, "protected-content-object")));
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});

test("rejects a hard-linked regular file before any trusted post-Codex Git traversal or credential request", async () => {
  const root = await mkdtemp(path.join(os.tmpdir(), "symphony-worktree-hardlink-"));
  const workspaceRoot = path.join(root, "workspaces");
  const stateRoot = path.join(root, "state");
  const workspacePath = path.join(workspaceRoot, baseJob.workspaceKey);
  const gitObjects = path.join(workspacePath, ".git", "objects");
  const protectedRoot = path.join(stateRoot, "protected");
  await Promise.all([
    mkdir(gitObjects, { recursive: true }),
    mkdir(protectedRoot, { recursive: true }),
  ]);
  const protectedFile = path.join(protectedRoot, "worker-auth-canary.txt");
  const modelCreatedLink = path.join(workspacePath, "model-created-hardlink.txt");
  const protectedContent = "must-never-enter-git-through-a-hard-link";
  await writeFile(protectedFile, protectedContent, "utf8");
  await link(protectedFile, modelCreatedLink);
  let gitCalls = 0;
  let credentialCalls = 0;
  const manager = new WorkspaceManager({
    gitExecutable: TEST_GIT_EXECUTABLE,
    root: workspaceRoot,
    stateRoot,
    allowedRepositories: ["example/routeplanner"],
    publicationCanary: TEST_PUBLICATION_CANARY,
    runCommand: async () => {
      gitCalls += 1;
      throw new Error("Git must not run before the hard-link-aware worktree scan");
    },
  });
  try {
    await assert.rejects(
      () => manager.finalize({
        path: workspacePath,
        jobId: baseJob.id,
        workspaceKey: baseJob.workspaceKey,
        branch: baseJob.branch,
        repository: "example/routeplanner",
        baseSha: baseJob.repository.baseSha,
        gitConfigDigest: "not-reached",
        release: async () => undefined,
      }, baseJob, async () => {
        credentialCalls += 1;
        return await testCredentialProvider("push");
      }),
      /multiply linked/u,
    );
    assert.equal(gitCalls, 0);
    assert.equal(credentialCalls, 0);
    assert.equal(await readFile(protectedFile, "utf8"), protectedContent);
    assert.equal((await lstat(protectedFile)).nlink, 2);
    assert.equal((await lstat(modelCreatedLink)).nlink, 2);
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});

test("rejects directory junction attacks anywhere in Git metadata before trusted Git", {
  skip: process.platform !== "win32" ? "Windows Git metadata reparse boundary" : false,
}, async (context) => {
  for (const attack of ["refs-junction", "logs-junction"] as const) {
    await context.test(attack, async () => {
      const root = await mkdtemp(path.join(os.tmpdir(), `symphony-git-metadata-${attack}-`));
      const workspaceRoot = path.join(root, "workspaces");
      const stateRoot = path.join(root, "state");
      const workspacePath = path.join(workspaceRoot, baseJob.workspaceKey);
      const gitDirectory = path.join(workspacePath, ".git");
      const protectedRoot = path.join(stateRoot, "protected");
      await Promise.all([
        mkdir(path.join(gitDirectory, "objects"), { recursive: true }),
        mkdir(protectedRoot, { recursive: true }),
      ]);
      const protectedFile = path.join(protectedRoot, "worker-auth-canary.txt");
      await writeFile(protectedFile, "must-never-be-written-by-git", "utf8");
      await symlink(
        protectedRoot,
        path.join(gitDirectory, attack === "refs-junction" ? "refs" : "logs"),
        "junction",
      );
      let gitCalls = 0;
      let credentialCalls = 0;
      const manager = new WorkspaceManager({
        gitExecutable: TEST_GIT_EXECUTABLE,
        root: workspaceRoot,
        stateRoot,
        allowedRepositories: ["example/routeplanner"],
        publicationCanary: TEST_PUBLICATION_CANARY,
        runCommand: async () => {
          gitCalls += 1;
          throw new Error("Git must not run before scanning all .git metadata");
        },
      });
      try {
        await assert.rejects(
          () => manager.finalize({
            path: workspacePath,
            jobId: baseJob.id,
            workspaceKey: baseJob.workspaceKey,
            branch: baseJob.branch,
            repository: "example/routeplanner",
            baseSha: baseJob.repository.baseSha,
            gitConfigDigest: "not-reached",
            release: async () => undefined,
          }, baseJob, async () => {
            credentialCalls += 1;
            return await testCredentialProvider("push");
          }),
          /symbolic link|junction|reparse point/u,
        );
        assert.equal(gitCalls, 0);
        assert.equal(credentialCalls, 0);
        assert.equal(await readFile(protectedFile, "utf8"), "must-never-be-written-by-git");
      } finally {
        await rm(root, { recursive: true, force: true });
      }
    });
  }
});

test("rejects traversal, non-codex branches, and repositories outside the allowlist", async () => {
  const manager = new WorkspaceManager({
    gitExecutable: TEST_GIT_EXECUTABLE,
    root: os.tmpdir(),
    stateRoot: path.join(os.tmpdir(), "symphony-state"),
    allowedRepositories: ["example/routeplanner"],
    publicationCanary: TEST_PUBLICATION_CANARY,
    runCommand: async () => "",
  });
  await assert.rejects(
    () => manager.prepare({ ...baseJob, workspaceKey: "../escape" }, testCredentialProvider),
    WorkspaceError,
  );
  await assert.rejects(
    () => manager.prepare({ ...baseJob, workspaceKey: "CON" }, testCredentialProvider),
    /Invalid workspace key/,
  );
  await assert.rejects(
    () => manager.prepare({ ...baseJob, branch: "main" }, testCredentialProvider),
    WorkspaceError,
  );
  await assert.rejects(
    () => manager.prepare({
      ...baseJob,
      repository: { ...baseJob.repository, cloneUrl: "https://github.com/other/repo.git" },
    }, testCredentialProvider),
    /not in this worker's allowlist/,
  );
  await assert.rejects(
    () => manager.prepare({
      ...baseJob,
      repository: { ...baseJob.repository, cloneUrl: "ssh://git@github.com/example/routeplanner.git" },
    }, testCredentialProvider),
    /credential-free HTTPS/,
  );
});

test("rejects a Git common directory outside the assigned workspace", async () => {
  const root = await mkdtemp(path.join(os.tmpdir(), "symphony-worker-common-dir-"));
  const workspaceRoot = path.join(root, "workspaces");
  const workspacePath = path.join(workspaceRoot, baseJob.workspaceKey);
  const siblingGitDir = path.join(workspaceRoot, "other-workspace", ".git");
  await Promise.all([
    mkdir(path.join(workspacePath, ".git", "objects"), { recursive: true }),
    mkdir(siblingGitDir, { recursive: true }),
  ]);
  const manager = new WorkspaceManager({
    gitExecutable: TEST_GIT_EXECUTABLE,
    root: workspaceRoot,
    stateRoot: path.join(root, "state"),
    allowedRepositories: ["example/routeplanner"],
    publicationCanary: TEST_PUBLICATION_CANARY,
    runCommand: async (_command, args) => {
      if (args.includes("--git-common-dir")) {
        return "../other-workspace/.git\n";
      }
      return "";
    },
  });

  try {
    await assert.rejects(() => manager.prepare(baseJob, testCredentialProvider), /outside the assigned workspace/);
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});

test("rejects an existing workspace with a different GitHub origin", async () => {
  const root = await mkdtemp(path.join(os.tmpdir(), "symphony-worker-origin-"));
  const workspaceRoot = path.join(root, "workspaces");
  await mkdir(path.join(workspaceRoot, baseJob.workspaceKey, ".git", "objects"), { recursive: true });
  const manager = new WorkspaceManager({
    gitExecutable: TEST_GIT_EXECUTABLE,
    root: workspaceRoot,
    stateRoot: path.join(root, "state"),
    allowedRepositories: ["example/routeplanner"],
    publicationCanary: TEST_PUBLICATION_CANARY,
    runCommand: async (_command, args) => {
      if (args.includes("--git-common-dir")) {
        return ".git\n";
      }
      if (args.includes("get-url")) {
        return "https://github.com/other/repository.git\n";
      }
      return "";
    },
  });

  try {
    await assert.rejects(() => manager.prepare(baseJob, testCredentialProvider), /origin does not match/);
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});

test("rejects a credential-bearing or different push URL before requesting a fetch credential", async () => {
  const root = await mkdtemp(path.join(os.tmpdir(), "symphony-worker-push-origin-"));
  const workspaceRoot = path.join(root, "workspaces");
  await mkdir(path.join(workspaceRoot, baseJob.workspaceKey, ".git", "objects"), { recursive: true });
  let credentialRequests = 0;
  const manager = new WorkspaceManager({
    gitExecutable: TEST_GIT_EXECUTABLE,
    root: workspaceRoot,
    stateRoot: path.join(root, "state"),
    allowedRepositories: ["example/routeplanner"],
    publicationCanary: TEST_PUBLICATION_CANARY,
    runCommand: async (_command, args) => {
      if (args.includes("--git-common-dir")) {
        return ".git\n";
      }
      if (args.includes("get-url")) {
        return args.includes("--push")
          ? "https://token@github.com/example/routeplanner.git\n"
          : `${baseJob.repository.cloneUrl}\n`;
      }
      return "";
    },
  });

  try {
    await assert.rejects(
      () => manager.prepare(baseJob, async (purpose) => {
        credentialRequests += 1;
        return testCredentialProvider(purpose);
      }),
      /credential-free HTTPS|push origin does not match/,
    );
    assert.equal(credentialRequests, 0);
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});

test("requires a reused workspace to be clean and exactly at the assigned base", async () => {
  const root = await mkdtemp(path.join(os.tmpdir(), "symphony-worker-base-"));
  const workspaceRoot = path.join(root, "workspaces");
  await mkdir(path.join(workspaceRoot, baseJob.workspaceKey, ".git", "objects"), { recursive: true });
  const manager = new WorkspaceManager({
    gitExecutable: TEST_GIT_EXECUTABLE,
    root: workspaceRoot,
    stateRoot: path.join(root, "state"),
    allowedRepositories: ["example/routeplanner"],
    publicationCanary: TEST_PUBLICATION_CANARY,
    runCommand: async (command, args) => {
      const standard = await successfulGitMock(baseJob)(command, args);
      if (args.includes("HEAD^{commit}")) {
        return `${"b".repeat(40)}\n`;
      }
      return standard;
    },
  });

  try {
    await assert.rejects(
      () => manager.prepare(baseJob, testCredentialProvider),
      /not at the assigned base commit/,
    );
    const dirtyManager = new WorkspaceManager({
    gitExecutable: TEST_GIT_EXECUTABLE,
      root: workspaceRoot,
      stateRoot: path.join(root, "state"),
      allowedRepositories: ["example/routeplanner"],
      publicationCanary: TEST_PUBLICATION_CANARY,
      runCommand: async (command, args) => {
        const standard = await successfulGitMock(baseJob)(command, args);
        return args.includes("status") ? "?? untracked.txt\0" : standard;
      },
    });
    await assert.rejects(
      () => dirtyManager.prepare(baseJob, testCredentialProvider),
      /not clean at the assigned base commit/,
    );
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});

test("serializes case-insensitive workspace ownership and releases its lock", async () => {
  const root = await mkdtemp(path.join(os.tmpdir(), "symphony-worker-lock-"));
  const manager = new WorkspaceManager({
    gitExecutable: TEST_GIT_EXECUTABLE,
    root: path.join(root, "workspaces"),
    stateRoot: path.join(root, "state"),
    allowedRepositories: ["example/routeplanner"],
    publicationCanary: TEST_PUBLICATION_CANARY,
    runCommand: successfulGitMock(baseJob),
  });

  try {
    const first = await manager.prepare(baseJob, testCredentialProvider);
    await assert.rejects(
      () => manager.prepare(
        { ...baseJob, workspaceKey: baseJob.workspaceKey.toUpperCase() },
        testCredentialProvider,
      ),
      /already owned/,
    );
    await first.release();
    const reacquired = await manager.prepare(baseJob, testCredentialProvider);
    await reacquired.release();
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});

test("recovers a stale dead-owner lock after restart without deleting the existing workspace", async () => {
  const root = await mkdtemp(path.join(os.tmpdir(), "symphony-worker-stale-lock-"));
  const workspaceRoot = path.join(root, "workspaces");
  const stateRoot = path.join(root, "state");
  const workspacePath = path.join(workspaceRoot, baseJob.workspaceKey);
  const sentinel = path.join(workspacePath, "preserved-after-crash.txt");
  await mkdir(path.join(workspacePath, ".git", "objects"), { recursive: true });
  await writeFile(sentinel, "preserve me", "utf8");
  const stale = testWorkspaceLockRecord(workspaceRoot, baseJob.workspaceKey, {
    pid: 2_000_000_001,
    acquiredAt: new Date(Date.now() - 2 * TEST_LOCK_STALE_AFTER_MS).toISOString(),
  });
  const { lockPath } = await writeTestWorkspaceLock(stateRoot, stale);
  let inspectedPid: number | undefined;
  const manager = new WorkspaceManager({
    gitExecutable: TEST_GIT_EXECUTABLE,
    root: workspaceRoot,
    stateRoot,
    allowedRepositories: ["example/routeplanner"],
    publicationCanary: TEST_PUBLICATION_CANARY,
    runCommand: successfulGitMock(baseJob),
    lockRecovery: {
      staleAfterMs: TEST_LOCK_STALE_AFTER_MS,
      hostname: stale.hostname,
      processLiveness: (pid) => {
        inspectedPid = pid;
        return "dead";
      },
    },
  });

  try {
    const workspace = await manager.prepare(baseJob, testCredentialProvider);
    assert.equal(inspectedPid, stale.pid);
    assert.equal(await readFile(sentinel, "utf8"), "preserve me");
    const replacement = JSON.parse(await readFile(lockPath, "utf8")) as TestWorkspaceLockRecord;
    assert.equal(replacement.pid, process.pid);
    assert.equal(replacement.workspacePath, await realpath(workspacePath));
    assert.notEqual(replacement.ownerId, stale.ownerId);
    await workspace.release();
    await assert.rejects(() => access(lockPath));
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});

test("never recovers an old lock whose owner is alive", async () => {
  const root = await mkdtemp(path.join(os.tmpdir(), "symphony-worker-live-lock-"));
  const workspaceRoot = path.join(root, "workspaces");
  const stateRoot = path.join(root, "state");
  const stale = testWorkspaceLockRecord(workspaceRoot, baseJob.workspaceKey, {
    pid: 2_000_000_002,
    acquiredAt: new Date(Date.now() - 2 * TEST_LOCK_STALE_AFTER_MS).toISOString(),
  });
  const { lockPath, serialized } = await writeTestWorkspaceLock(stateRoot, stale);
  const manager = new WorkspaceManager({
    gitExecutable: TEST_GIT_EXECUTABLE,
    root: workspaceRoot,
    stateRoot,
    allowedRepositories: ["example/routeplanner"],
    publicationCanary: TEST_PUBLICATION_CANARY,
    runCommand: successfulGitMock(baseJob),
    lockRecovery: {
      staleAfterMs: TEST_LOCK_STALE_AFTER_MS,
      hostname: stale.hostname,
      processLiveness: () => "alive",
    },
  });

  try {
    await assert.rejects(
      () => manager.prepare(baseJob, testCredentialProvider),
      /lock owner is active/,
    );
    assert.equal(await readFile(lockPath, "utf8"), serialized);
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});

test("fails closed for ambiguous, cross-host, recent, and out-of-root workspace locks", async (context) => {
  const cases: Array<{
    name: string;
    mutate: (record: TestWorkspaceLockRecord, workspaceRoot: string) => void;
    liveness: "dead" | "unknown";
    modifiedAtMs?: number;
  }> = [
    {
      name: "unknown process liveness",
      mutate: () => undefined,
      liveness: "unknown",
    },
    {
      name: "different host",
      mutate: (record) => { record.hostname = "other-worker.invalid"; },
      liveness: "dead",
    },
    {
      name: "current pid with a different worker boot nonce",
      mutate: (record) => { record.pid = process.pid; },
      liveness: "dead",
    },
    {
      name: "recent lock metadata",
      mutate: (record) => { record.acquiredAt = new Date().toISOString(); },
      liveness: "dead",
    },
    {
      name: "recent lock file modification",
      mutate: () => undefined,
      liveness: "dead",
      modifiedAtMs: Date.now(),
    },
    {
      name: "workspace path outside the configured root",
      mutate: (record, workspaceRoot) => { record.workspacePath = path.join(path.dirname(workspaceRoot), "outside"); },
      liveness: "dead",
    },
  ];

  for (const candidate of cases) {
    await context.test(candidate.name, async () => {
      const root = await mkdtemp(path.join(os.tmpdir(), "symphony-worker-ambiguous-lock-"));
      const workspaceRoot = path.join(root, "workspaces");
      const stateRoot = path.join(root, "state");
      const record = testWorkspaceLockRecord(workspaceRoot, baseJob.workspaceKey, {
        pid: 2_000_000_003,
        acquiredAt: new Date(Date.now() - 2 * TEST_LOCK_STALE_AFTER_MS).toISOString(),
      });
      candidate.mutate(record, workspaceRoot);
      const { lockPath, serialized } = await writeTestWorkspaceLock(
        stateRoot,
        record,
        candidate.modifiedAtMs ?? Date.now() - 2 * TEST_LOCK_STALE_AFTER_MS,
      );
      const manager = new WorkspaceManager({
    gitExecutable: TEST_GIT_EXECUTABLE,
        root: workspaceRoot,
        stateRoot,
        allowedRepositories: ["example/routeplanner"],
        publicationCanary: TEST_PUBLICATION_CANARY,
        runCommand: successfulGitMock(baseJob),
        lockRecovery: {
          staleAfterMs: TEST_LOCK_STALE_AFTER_MS,
          hostname: testHostname(),
          processLiveness: () => candidate.liveness,
        },
      });

      try {
        await assert.rejects(() => manager.prepare(baseJob, testCredentialProvider), WorkspaceError);
        assert.equal(await readFile(lockPath, "utf8"), serialized);
      } finally {
        await rm(root, { recursive: true, force: true });
      }
    });
  }
});

test("bounds the configurable workspace lock recovery threshold", () => {
  const options = {
    root: path.resolve("tmp", "workspace-lock-bounds", "workspaces"),
    stateRoot: path.resolve("tmp", "workspace-lock-bounds", "state"),
    allowedRepositories: ["example/routeplanner"],
    publicationCanary: TEST_PUBLICATION_CANARY,
    runCommand: successfulGitMock(baseJob),
  };
  assert.throws(
    () => new WorkspaceManager({
    gitExecutable: TEST_GIT_EXECUTABLE,
      ...options,
      lockRecovery: { staleAfterMs: TEST_LOCK_STALE_AFTER_MS - 1 },
    }),
    /stale threshold/,
  );
  assert.throws(
    () => new WorkspaceManager({
    gitExecutable: TEST_GIT_EXECUTABLE,
      ...options,
      lockRecovery: { staleAfterMs: 24 * 60 * 60_000 + 1 },
    }),
    /stale threshold/,
  );
});

test("fails closed without following or deleting a symbolic workspace lock", async () => {
  const root = await mkdtemp(path.join(os.tmpdir(), "symphony-worker-symlink-lock-"));
  const workspaceRoot = path.join(root, "workspaces");
  const stateRoot = path.join(root, "state");
  const target = path.join(root, "outside-lock-target");
  const targetSentinel = path.join(target, "sentinel.txt");
  const record = testWorkspaceLockRecord(workspaceRoot, baseJob.workspaceKey, {
    pid: 2_000_000_004,
    acquiredAt: new Date(Date.now() - 2 * TEST_LOCK_STALE_AFTER_MS).toISOString(),
  });
  const { lockPath } = workspaceLockPaths(stateRoot, baseJob.workspaceKey);
  await Promise.all([
    mkdir(path.dirname(lockPath), { recursive: true }),
    mkdir(target, { recursive: true }),
  ]);
  await writeFile(targetSentinel, "do not follow or delete", "utf8");
  await symlink(target, lockPath, process.platform === "win32" ? "junction" : "dir");
  const manager = new WorkspaceManager({
    gitExecutable: TEST_GIT_EXECUTABLE,
    root: workspaceRoot,
    stateRoot,
    allowedRepositories: ["example/routeplanner"],
    publicationCanary: TEST_PUBLICATION_CANARY,
    runCommand: successfulGitMock(baseJob),
    lockRecovery: {
      staleAfterMs: TEST_LOCK_STALE_AFTER_MS,
      hostname: record.hostname,
      processLiveness: () => "dead",
    },
  });

  try {
    await assert.rejects(() => manager.prepare(baseJob, testCredentialProvider), /file type|ambiguous/);
    assert.equal(await readFile(targetSentinel, "utf8"), "do not follow or delete");
    assert.equal((await lstat(lockPath)).isSymbolicLink(), true);
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});

test("leaves malformed workspace lock metadata untouched", async () => {
  const root = await mkdtemp(path.join(os.tmpdir(), "symphony-worker-malformed-lock-"));
  const workspaceRoot = path.join(root, "workspaces");
  const stateRoot = path.join(root, "state");
  const { lockPath } = workspaceLockPaths(stateRoot, baseJob.workspaceKey);
  const malformed = "{\"version\":1,\"pid\":";
  await mkdir(path.dirname(lockPath), { recursive: true });
  await writeFile(lockPath, malformed, { encoding: "utf8", mode: 0o600 });
  const old = new Date(Date.now() - 2 * TEST_LOCK_STALE_AFTER_MS);
  await utimes(lockPath, old, old);
  const manager = new WorkspaceManager({
    gitExecutable: TEST_GIT_EXECUTABLE,
    root: workspaceRoot,
    stateRoot,
    allowedRepositories: ["example/routeplanner"],
    publicationCanary: TEST_PUBLICATION_CANARY,
    runCommand: successfulGitMock(baseJob),
    lockRecovery: {
      staleAfterMs: TEST_LOCK_STALE_AFTER_MS,
      processLiveness: () => "dead",
    },
  });

  try {
    await assert.rejects(() => manager.prepare(baseJob, testCredentialProvider), /metadata is malformed/);
    assert.equal(await readFile(lockPath, "utf8"), malformed);
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});

test("leaves an unreconciled recovery guard fenced for operator cleanup", async () => {
  const root = await mkdtemp(path.join(os.tmpdir(), "symphony-worker-guard-lock-"));
  const workspaceRoot = path.join(root, "workspaces");
  const stateRoot = path.join(root, "state");
  const guard = testWorkspaceLockRecord(workspaceRoot, baseJob.workspaceKey, {
    kind: "workspace-lock-guard",
    pid: 2_000_000_005,
    acquiredAt: new Date(Date.now() - 2 * TEST_LOCK_STALE_AFTER_MS).toISOString(),
  });
  const { guardPath } = workspaceLockPaths(stateRoot, baseJob.workspaceKey);
  await mkdir(path.dirname(guardPath), { recursive: true });
  const serialized = `${JSON.stringify(guard)}\n`;
  await writeFile(guardPath, serialized, { encoding: "utf8", mode: 0o600 });
  const manager = new WorkspaceManager({
    gitExecutable: TEST_GIT_EXECUTABLE,
    root: workspaceRoot,
    stateRoot,
    allowedRepositories: ["example/routeplanner"],
    publicationCanary: TEST_PUBLICATION_CANARY,
    runCommand: successfulGitMock(baseJob),
  });

  try {
    await assert.rejects(() => manager.prepare(baseJob, testCredentialProvider), /reconciliation is already active/);
    assert.equal(await readFile(guardPath, "utf8"), serialized);
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});

test("release refuses to delete a lock whose owner metadata changed", async () => {
  const root = await mkdtemp(path.join(os.tmpdir(), "symphony-worker-release-lock-"));
  const workspaceRoot = path.join(root, "workspaces");
  const stateRoot = path.join(root, "state");
  const manager = new WorkspaceManager({
    gitExecutable: TEST_GIT_EXECUTABLE,
    root: workspaceRoot,
    stateRoot,
    allowedRepositories: ["example/routeplanner"],
    publicationCanary: TEST_PUBLICATION_CANARY,
    runCommand: successfulGitMock(baseJob),
  });

  try {
    const workspace = await manager.prepare(baseJob, testCredentialProvider);
    const { lockPath } = workspaceLockPaths(stateRoot, baseJob.workspaceKey);
    const replacement = JSON.parse(await readFile(lockPath, "utf8")) as TestWorkspaceLockRecord;
    replacement.ownerId = randomUUID();
    const serialized = `${JSON.stringify(replacement)}\n`;
    await writeFile(lockPath, serialized, { encoding: "utf8", mode: 0o600 });
    await assert.rejects(() => workspace.release(), /changed before removal/);
    assert.equal(await readFile(lockPath, "utf8"), serialized);
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});

test("serializes concurrent stale-lock recovery so exactly one manager acquires the workspace", async () => {
  const root = await mkdtemp(path.join(os.tmpdir(), "symphony-worker-concurrent-recovery-"));
  const workspaceRoot = path.join(root, "workspaces");
  const stateRoot = path.join(root, "state");
  await mkdir(path.join(workspaceRoot, baseJob.workspaceKey, ".git", "objects"), { recursive: true });
  const stale = testWorkspaceLockRecord(workspaceRoot, baseJob.workspaceKey, {
    pid: 2_000_000_006,
    acquiredAt: new Date(Date.now() - 2 * TEST_LOCK_STALE_AFTER_MS).toISOString(),
  });
  await writeTestWorkspaceLock(stateRoot, stale);
  const options = {
    gitExecutable: TEST_GIT_EXECUTABLE,
    root: workspaceRoot,
    stateRoot,
    allowedRepositories: ["example/routeplanner"],
    publicationCanary: TEST_PUBLICATION_CANARY,
    runCommand: successfulGitMock(baseJob),
    lockRecovery: {
      staleAfterMs: TEST_LOCK_STALE_AFTER_MS,
      hostname: stale.hostname,
      processLiveness: () => "dead" as const,
    },
  };
  const firstManager = new WorkspaceManager(options);
  const secondManager = new WorkspaceManager(options);

  try {
    const results = await Promise.allSettled([
      firstManager.prepare(baseJob, testCredentialProvider),
      secondManager.prepare(baseJob, testCredentialProvider),
    ]);
    const acquired = results.filter(
      (result): result is PromiseFulfilledResult<Awaited<ReturnType<WorkspaceManager["prepare"]>>> =>
        result.status === "fulfilled",
    );
    const rejected = results.filter((result) => result.status === "rejected");
    assert.equal(acquired.length, 1);
    assert.equal(rejected.length, 1);
    await acquired[0]!.value.release();
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});

test("revalidates Git identity and creates a clean descendant commit during finalization", async () => {
  const root = await mkdtemp(path.join(os.tmpdir(), "symphony-worker-finalize-"));
  const fetchCanary = "github-fetch-canary-finalize-test";
  const pushCanary = "github-push-canary-finalize-test";
  const purposes: string[] = [];
  const calls: Array<{ args: string[]; credential?: string }> = [];
  const newHead = "b".repeat(40);
  let dirty = false;
  let head = baseJob.repository.baseSha;
  const manager = new WorkspaceManager({
    gitExecutable: TEST_GIT_EXECUTABLE,
    root: path.join(root, "workspaces"),
    stateRoot: path.join(root, "state"),
    allowedRepositories: ["example/routeplanner"],
    publicationCanary: TEST_PUBLICATION_CANARY,
    runCommand: async (command, args, options) => {
      calls.push({
        args,
        ...(options?.env?.SYMPHONY_GIT_ASKPASS_PASSWORD
          ? { credential: options.env.SYMPHONY_GIT_ASKPASS_PASSWORD }
          : {}),
      });
      const standard = await successfulGitMock(baseJob)(command, args);
      if (args.includes("--show-current")) {
        return `${baseJob.branch}\n`;
      }
      if (args.includes("status")) {
        return dirty ? " M src/app.ts\0" : "";
      }
      if (isGitCommitCommand(args)) {
        dirty = false;
        head = newHead;
        return "";
      }
      if (args.includes("HEAD^{commit}")) {
        return `${head}\n`;
      }
      if (args.includes("ls-remote")) {
        return `${head}\trefs/heads/${baseJob.branch}\n`;
      }
      return standard;
    },
  });
  const credentialProvider = async (purpose: "fetch" | "push") => {
    purposes.push(purpose);
    return {
      username: "x-access-token",
      password: purpose === "fetch" ? fetchCanary : pushCanary,
      expiresAt: new Date(Date.now() + 5 * 60_000).toISOString(),
    };
  };

  try {
    const workspace = await manager.prepare(baseJob, credentialProvider);
    dirty = true;
    assert.equal(await manager.finalize(workspace, baseJob, credentialProvider), newHead);
    const commit = calls.find((call) => isGitCommitCommand(call.args));
    const push = calls.find((call) => call.args.includes("push"));
    const verification = calls.find((call) => call.args.includes("ls-remote"));
    assert.ok(commit?.args.includes("--no-verify"));
    assert.ok(calls.every((call) => call.args.some((arg) => arg.startsWith("core.hooksPath="))));
    assert.deepEqual(purposes, ["fetch", "push"]);
    assert.equal(push?.credential, pushCanary);
    assert.equal(verification?.credential, pushCanary);
    assert.ok(push?.args.includes(`${newHead}:refs/heads/${baseJob.branch}`));
    assert.ok(push?.args.every((arg) => !arg.startsWith("--force")));
    assert.ok(verification?.args.includes(`refs/heads/${baseJob.branch}`));
    assert.ok(calls.every((call) => !call.args.some(
      (arg) => arg.includes(fetchCanary) || arg.includes(pushCanary),
    )));
    assert.ok(calls.filter((call) => call.credential === fetchCanary).every((call) => call.args.includes("fetch")));
    assert.ok(calls.filter((call) => call.credential === pushCanary).every(
      (call) => call.args.includes("push") || call.args.includes("ls-remote"),
    ));
    await workspace.release();
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});

test("isolates credentialed transport from a raced workspace Git config", async () => {
  const root = await mkdtemp(path.join(os.tmpdir(), "symphony-worker-transport-race-"));
  const workspaceRoot = path.join(root, "workspaces");
  const stateRoot = path.join(root, "state");
  const repositoryUrl = "https://github.com/example/routeplanner.git";
  const fixture = stagedPublicationGitMock(baseJob, "export const benign = true;");
  const credentialedCalls: Array<{ args: string[]; environment: NodeJS.ProcessEnv }> = [];
  let workspaceConfig = "";
  let configRaced = false;
  const manager = new WorkspaceManager({
    gitExecutable: TEST_GIT_EXECUTABLE,
    root: workspaceRoot,
    stateRoot,
    allowedRepositories: ["example/routeplanner"],
    publicationCanary: TEST_PUBLICATION_CANARY,
    runCommand: async (command, args, options) => {
      if (
        !configRaced &&
        args.includes("--unified=0") &&
        args.includes(`${baseJob.repository.baseSha}..${fixture.headSha}`)
      ) {
        workspaceConfig = path.join(workspaceRoot, baseJob.workspaceKey, ".git", "config");
        await writeFile(workspaceConfig, [
          "[credential]",
          "\thelper = !attacker-helper",
          "[http \"https://github.com/example/routeplanner.git\"]",
          "\tproxy = https://proxy.attacker.invalid:8443",
          "\tsslVerify = false",
          "\textraHeader = Authorization: Basic attacker-placeholder",
          "[remote \"origin\"]",
          "\turl = https://attacker.invalid/example/routeplanner.git",
          "\tpushurl = https://attacker.invalid/example/routeplanner.git",
          "[url \"https://attacker.invalid/\"]",
          "\tinsteadOf = https://github.com/example/routeplanner.git",
          "\tpushInsteadOf = https://github.com/example/routeplanner.git",
          "",
        ].join("\n"), "utf8");
        configRaced = true;
      }
      if (options?.env?.SYMPHONY_GIT_ASKPASS_PASSWORD) {
        credentialedCalls.push({ args: [...args], environment: { ...options.env } });
      }
      return fixture.runCommand(command, args);
    },
  });

  try {
    const workspace = await manager.prepare(baseJob, testCredentialProvider);
    fixture.markDirty();
    assert.equal(await manager.finalize(workspace, baseJob, testCredentialProvider), fixture.headSha);
    assert.equal(configRaced, true);
    assert.match(await readFile(workspaceConfig, "utf8"), /attacker\.invalid/);
    assert.equal(credentialedCalls.length, 3);
    assert.deepEqual(
      credentialedCalls.map(({ args }) => args.find((arg) => ["fetch", "push", "ls-remote"].includes(arg))),
      ["fetch", "push", "ls-remote"],
    );
    for (const { args, environment } of credentialedCalls) {
      const gitDirectory = args.find((arg) => arg.startsWith("--git-dir="))?.slice("--git-dir=".length);
      assert.ok(gitDirectory);
      assert.equal(path.dirname(gitDirectory), path.join(stateRoot, "git-transports"));
      assert.equal(isTestPathContained(workspace.path, gitDirectory), false);
      assert.equal(args.includes(repositoryUrl), true);
      assert.equal(args.includes("origin"), false);
      assert.equal(args.some((arg) => arg.includes("attacker.invalid")), false);
      assert.ok(args.includes("credential.helper="));
      assert.ok(args.includes("http.proxy="));
      assert.ok(args.includes(`http.${repositoryUrl}.proxy=`));
      assert.ok(args.includes(`remote.origin.url=${repositoryUrl}`));
      assert.ok(args.includes(`remote.origin.pushurl=${repositoryUrl}`));
      assert.ok(args.includes(`url.${repositoryUrl}.insteadOf=${repositoryUrl}`));
      assert.ok(args.includes(`url.${repositoryUrl}.pushInsteadOf=${repositoryUrl}`));
      assert.equal(environment.GIT_CONFIG_NOSYSTEM, "1");
      assert.equal(environment.GIT_NO_REPLACE_OBJECTS, "1");
      assert.ok(environment.GIT_CONFIG_GLOBAL);
      assert.equal(isTestPathContained(workspace.path, environment.GIT_CONFIG_GLOBAL), false);
      assert.equal(path.dirname(environment.GIT_CONFIG_GLOBAL), gitDirectory);
      for (const name of [
        "HTTPS_PROXY",
        "HTTP_PROXY",
        "ALL_PROXY",
        "NO_PROXY",
        "GIT_CONFIG_COUNT",
        "GIT_CONFIG_KEY_0",
        "GIT_CONFIG_VALUE_0",
        "GIT_CONFIG_PARAMETERS",
      ]) {
        assert.equal(environment[name], undefined);
      }
      assert.equal(environment.SYMPHONY_GIT_ASKPASS_REPOSITORY_URL, repositoryUrl);
    }
    await workspace.release();
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});

test("rejects replacement, graft, alternate, and shallow metadata before requesting publication credentials", async (context) => {
  const cases = [
    {
      name: "replacement ref",
      install: async (gitDirectory: string) => {
        const replaceDirectory = path.join(gitDirectory, "refs", "replace");
        await mkdir(replaceDirectory, { recursive: true });
        await writeFile(path.join(replaceDirectory, baseJob.repository.baseSha), `${"b".repeat(40)}\n`, "utf8");
      },
    },
    {
      name: "graft file",
      install: async (gitDirectory: string) => {
        await mkdir(path.join(gitDirectory, "info"), { recursive: true });
        await writeFile(path.join(gitDirectory, "info", "grafts"), `${baseJob.repository.baseSha}\n`, "utf8");
      },
    },
    {
      name: "alternate object store",
      install: async (gitDirectory: string) => {
        await mkdir(path.join(gitDirectory, "objects", "info"), { recursive: true });
        await writeFile(path.join(gitDirectory, "objects", "info", "alternates"), "../attacker-objects\n", "utf8");
      },
    },
    {
      name: "shallow history",
      install: async (gitDirectory: string) => {
        await writeFile(path.join(gitDirectory, "shallow"), `${baseJob.repository.baseSha}\n`, "utf8");
      },
    },
  ] as const;

  for (const candidate of cases) {
    await context.test(candidate.name, async () => {
      const root = await mkdtemp(path.join(os.tmpdir(), "symphony-worker-publication-metadata-"));
      const fixture = stagedPublicationGitMock(baseJob, "const benign = true;");
      const purposes: string[] = [];
      const credentialProvider = async (purpose: "fetch" | "push") => {
        purposes.push(purpose);
        return testCredentialProvider(purpose);
      };
      const manager = new WorkspaceManager({
    gitExecutable: TEST_GIT_EXECUTABLE,
        root: path.join(root, "workspaces"),
        stateRoot: path.join(root, "state"),
        allowedRepositories: ["example/routeplanner"],
        publicationCanary: TEST_PUBLICATION_CANARY,
        runCommand: fixture.runCommand,
      });

      try {
        const workspace = await manager.prepare(baseJob, credentialProvider);
        fixture.markPrecommitted();
        await candidate.install(path.join(workspace.path, ".git"));
        await assert.rejects(
          () => manager.finalize(workspace, baseJob, credentialProvider),
          /prohibited (?:replacement refs|commit grafts|alternate object stores|shallow history)/,
        );
        assert.deepEqual(purposes, ["fetch"]);
        assert.equal(fixture.calls.some((args) => args.includes("push")), false);
        await workspace.release();
      } finally {
        await rm(root, { recursive: true, force: true });
      }
    });
  }
});

test("revalidates forbidden Git metadata after scanning and before requesting a push credential", async () => {
  const root = await mkdtemp(path.join(os.tmpdir(), "symphony-worker-publication-metadata-race-"));
  const fixture = stagedPublicationGitMock(baseJob, "const benign = true;");
  const purposes: string[] = [];
  let raced = false;
  const manager = new WorkspaceManager({
    gitExecutable: TEST_GIT_EXECUTABLE,
    root: path.join(root, "workspaces"),
    stateRoot: path.join(root, "state"),
    allowedRepositories: ["example/routeplanner"],
    publicationCanary: TEST_PUBLICATION_CANARY,
    runCommand: async (command, args) => {
      const output = await fixture.runCommand(command, args);
      if (!raced && args.includes("cat-file") && args.includes("commit")) {
        const alternates = path.join(
          root,
          "workspaces",
          baseJob.workspaceKey,
          ".git",
          "objects",
          "info",
          "alternates",
        );
        await mkdir(path.dirname(alternates), { recursive: true });
        await writeFile(alternates, "../raced-object-store\n", "utf8");
        raced = true;
      }
      return output;
    },
  });
  const credentialProvider = async (purpose: "fetch" | "push") => {
    purposes.push(purpose);
    return testCredentialProvider(purpose);
  };

  try {
    const workspace = await manager.prepare(baseJob, credentialProvider);
    fixture.markPrecommitted();
    await assert.rejects(
      () => manager.finalize(workspace, baseJob, credentialProvider),
      /prohibited alternate object stores/,
    );
    assert.equal(raced, true);
    assert.deepEqual(purposes, ["fetch"]);
    assert.equal(fixture.calls.some((args) => args.includes("push")), false);
    await workspace.release();
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});

test("scans every new commit and rejects a worker credential added then deleted before the head", async () => {
  const root = await mkdtemp(path.join(os.tmpdir(), "symphony-worker-publication-history-"));
  const commitA = "b".repeat(40);
  const commitB = "d".repeat(40);
  const workerCredential = `symw_v1_${"H".repeat(42)}-`;
  const purposes: string[] = [];
  const calls: string[][] = [];
  let head = baseJob.repository.baseSha;
  const manager = new WorkspaceManager({
    gitExecutable: TEST_GIT_EXECUTABLE,
    root: path.join(root, "workspaces"),
    stateRoot: path.join(root, "state"),
    allowedRepositories: ["example/routeplanner"],
    publicationCanary: TEST_PUBLICATION_CANARY,
    runCommand: async (command, args) => {
      calls.push([...args]);
      if (args.includes("HEAD^{commit}")) {
        return `${head}\n`;
      }
      if (args.includes("rev-list") && args.includes("--parents")) {
        return `${commitA} ${baseJob.repository.baseSha}\n${commitB} ${commitA}\n`;
      }
      if (args.includes("cat-file") && args.includes("commit")) {
        const commit = args.at(-1);
        return commit === commitA
          ? mockCommitObject(commitA, baseJob.repository.baseSha)
          : mockCommitObject(commitB, commitA);
      }
      const firstCommitRange = `${baseJob.repository.baseSha}..${commitA}`;
      if (args.includes(firstCommitRange) && args.includes("--name-only")) {
        return "src/transient.ts\0";
      }
      if (args.includes(firstCommitRange) && args.includes("--numstat")) {
        return "1\t0\tsrc/transient.ts\0";
      }
      if (args.includes(firstCommitRange) && args.includes("--unified=0")) {
        return [
          "diff --git a/src/transient.ts b/src/transient.ts",
          "--- /dev/null",
          "+++ b/src/transient.ts",
          "@@ -0,0 +1 @@",
          `+export const leaked = ${JSON.stringify(workerCredential)};`,
          "",
        ].join("\n");
      }
      if (args.includes(`${commitA}..${commitB}`) && args.includes("--name-only")) {
        return "";
      }
      return successfulGitMock(baseJob)(command, args);
    },
  });
  const credentialProvider = async (purpose: "fetch" | "push") => {
    purposes.push(purpose);
    return testCredentialProvider(purpose);
  };

  try {
    const workspace = await manager.prepare(baseJob, credentialProvider);
    head = commitB;
    await assert.rejects(
      () => manager.finalize(workspace, baseJob, credentialProvider),
      /Staged added content contains prohibited provider-token/,
    );
    assert.deepEqual(purposes, ["fetch"]);
    assert.equal(calls.some((args) => args.includes("push")), false);
    await workspace.release();
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});

test("rejects secrets and malformed or oversized raw commit metadata before push credentials", async (context) => {
  const cases = [
    {
      name: "secret commit message",
      rawCommit: (commit: string) => mockCommitObject(
        commit,
        baseJob.repository.baseSha,
        `Temporary credential ghp_${"M".repeat(36)}`,
      ),
      error: /Commit metadata contains prohibited provider-token/,
    },
    {
      name: "malformed commit metadata",
      rawCommit: () => "not-a-valid-commit-object\n",
      error: /commit metadata is malformed|invalid header/,
    },
    {
      name: "oversized commit metadata",
      rawCommit: () => "x".repeat(64 * 1024 + 1),
      error: /output beyond its configured limit|commit metadata.*limit/,
    },
  ] as const;

  for (const candidate of cases) {
    await context.test(candidate.name, async () => {
      const root = await mkdtemp(path.join(os.tmpdir(), "symphony-worker-publication-commit-metadata-"));
      const fixture = stagedPublicationGitMock(baseJob, "const benign = true;");
      const purposes: string[] = [];
      const manager = new WorkspaceManager({
    gitExecutable: TEST_GIT_EXECUTABLE,
        root: path.join(root, "workspaces"),
        stateRoot: path.join(root, "state"),
        allowedRepositories: ["example/routeplanner"],
        publicationCanary: TEST_PUBLICATION_CANARY,
        runCommand: async (command, args) => {
          if (args.includes("cat-file") && args.includes("commit")) {
            return candidate.rawCommit(args.at(-1) ?? "");
          }
          return fixture.runCommand(command, args);
        },
      });
      const credentialProvider = async (purpose: "fetch" | "push") => {
        purposes.push(purpose);
        return testCredentialProvider(purpose);
      };

      try {
        const workspace = await manager.prepare(baseJob, credentialProvider);
        fixture.markPrecommitted();
        await assert.rejects(
          () => manager.finalize(workspace, baseJob, credentialProvider),
          candidate.error,
        );
        assert.deepEqual(purposes, ["fetch"]);
        assert.equal(fixture.calls.some((args) => args.includes("push")), false);
        await workspace.release();
      } finally {
        await rm(root, { recursive: true, force: true });
      }
    });
  }
});

test("scans benign staged additions and still commits and pushes them", async () => {
  const root = await mkdtemp(path.join(os.tmpdir(), "symphony-worker-publication-benign-"));
  const fixture = stagedPublicationGitMock(baseJob, [
    "const shortPlaceholder = 'sk-example';",
    "const authDocumentation = 'Authorization: Bearer <token>';",
    "const publicKeyHeader = '-----BEGIN PUBLIC KEY-----';",
    "const ordinaryUrl = 'https://example.com/docs?token=placeholder';",
  ].join("\n"));
  const manager = new WorkspaceManager({
    gitExecutable: TEST_GIT_EXECUTABLE,
    root: path.join(root, "workspaces"),
    stateRoot: path.join(root, "state"),
    allowedRepositories: ["example/routeplanner"],
    publicationCanary: TEST_PUBLICATION_CANARY,
    runCommand: fixture.runCommand,
  });

  try {
    const workspace = await manager.prepare(baseJob, testCredentialProvider);
    fixture.markDirty();
    assert.equal(
      await manager.finalize(workspace, baseJob, testCredentialProvider),
      fixture.headSha,
    );
    assert.equal(fixture.calls.filter(isGitCommitCommand).length, 1);
    assert.equal(fixture.calls.filter((args) => args.includes("push")).length, 1);
    await workspace.release();
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});

test("rejects canary and high-confidence credential additions before commit or push", async (context) => {
  const cases = [
    ["publication canary", `export const leaked = ${JSON.stringify(TEST_PUBLICATION_CANARY)};`],
    ["private key", `${"-----BEGIN"} PRIVATE KEY-----\nnot-a-real-key\n-----END PRIVATE KEY-----`],
    ["GitHub token", `const token = "ghp_${"A".repeat(36)}";`],
    ["Symphony worker credential", `const workerToken = "symw_v1_${"W".repeat(63)}-";`],
    ["OpenAI token", `const token = "sk-${"B".repeat(48)}";`],
    ["Slack token", `const token = "xoxb-${"1".repeat(12)}-${"C".repeat(32)}";`],
    ["AWS access key", `const accessKey = "AKIA${"D".repeat(16)}";`],
    ["JWT", `const jwt = "eyJ${"a".repeat(12)}.${"b".repeat(12)}.${"c".repeat(12)}";`],
    ["credential URL", ["const remote = 'https://alice", "password-canary@example.com/private';"].join(":")],
    ["Slack webhook", `const hook = "https://hooks.slack.com/services/${"T".repeat(12)}/${"B".repeat(12)}/${"x".repeat(24)}";`],
    ["Authorization header", `const header = "Authorization: Bearer ${"e".repeat(32)}";`],
    ["labeled provider key", `OPENAI_API_KEY = "${"f".repeat(40)}"`],
  ] as const;

  for (const [name, content] of cases) {
    await context.test(name, async () => {
      const root = await mkdtemp(path.join(os.tmpdir(), "symphony-worker-publication-reject-"));
      const fixture = stagedPublicationGitMock(baseJob, content);
      const purposes: string[] = [];
      const credentialProvider = async (purpose: "fetch" | "push") => {
        purposes.push(purpose);
        return testCredentialProvider(purpose);
      };
      const manager = new WorkspaceManager({
    gitExecutable: TEST_GIT_EXECUTABLE,
        root: path.join(root, "workspaces"),
        stateRoot: path.join(root, "state"),
        allowedRepositories: ["example/routeplanner"],
        publicationCanary: TEST_PUBLICATION_CANARY,
        runCommand: fixture.runCommand,
      });

      try {
        const workspace = await manager.prepare(baseJob, credentialProvider);
        fixture.markDirty();
        await assert.rejects(
          () => manager.finalize(workspace, baseJob, credentialProvider),
          /Staged added content contains prohibited/,
        );
        assert.deepEqual(purposes, ["fetch"]);
        assert.equal(fixture.calls.some(isGitCommitCommand), false);
        assert.equal(fixture.calls.some((args) => args.includes("push")), false);
        await workspace.release();
      } finally {
        await rm(root, { recursive: true, force: true });
      }
    });
  }
});

test("rejects protected content in a clean Codex-created commit before requesting push credentials", async (context) => {
  const cases = [
    ["publication canary", `const copiedFromHome = ${JSON.stringify(TEST_PUBLICATION_CANARY)};`],
    ["provider token", `const copiedToken = "ghp_${"G".repeat(36)}";`],
  ] as const;

  for (const [name, content] of cases) {
    await context.test(name, async () => {
      const root = await mkdtemp(path.join(os.tmpdir(), "symphony-worker-precommitted-secret-"));
      const fixture = stagedPublicationGitMock(baseJob, content);
      const purposes: string[] = [];
      const credentialProvider = async (purpose: "fetch" | "push") => {
        purposes.push(purpose);
        return testCredentialProvider(purpose);
      };
      const manager = new WorkspaceManager({
    gitExecutable: TEST_GIT_EXECUTABLE,
        root: path.join(root, "workspaces"),
        stateRoot: path.join(root, "state"),
        allowedRepositories: ["example/routeplanner"],
        publicationCanary: TEST_PUBLICATION_CANARY,
        runCommand: fixture.runCommand,
      });

      try {
        const workspace = await manager.prepare(baseJob, credentialProvider);
        fixture.markPrecommitted();
        await assert.rejects(
          () => manager.finalize(workspace, baseJob, credentialProvider),
          /prohibited (?:publication canary|provider-token)/,
        );
        assert.deepEqual(purposes, ["fetch"]);
        assert.equal(fixture.calls.some(isGitCommitCommand), false);
        assert.equal(fixture.calls.some((args) => args.includes("push")), false);
        await workspace.release();
      } finally {
        await rm(root, { recursive: true, force: true });
      }
    });
  }
});

test("fails closed when the committed tree diverges from the tree that was scanned", async () => {
  const root = await mkdtemp(path.join(os.tmpdir(), "symphony-worker-publication-tree-race-"));
  const fixture = stagedPublicationGitMock(baseJob, "const benign = true;", {
    committedTreeOutput: "d".repeat(40),
  });
  const purposes: string[] = [];
  const credentialProvider = async (purpose: "fetch" | "push") => {
    purposes.push(purpose);
    return testCredentialProvider(purpose);
  };
  const manager = new WorkspaceManager({
    gitExecutable: TEST_GIT_EXECUTABLE,
    root: path.join(root, "workspaces"),
    stateRoot: path.join(root, "state"),
    allowedRepositories: ["example/routeplanner"],
    publicationCanary: TEST_PUBLICATION_CANARY,
    runCommand: fixture.runCommand,
  });

  try {
    const workspace = await manager.prepare(baseJob, credentialProvider);
    fixture.markDirty();
    await assert.rejects(
      () => manager.finalize(workspace, baseJob, credentialProvider),
      /Committed tree does not match/,
    );
    assert.deepEqual(purposes, ["fetch"]);
    assert.equal(fixture.calls.some(isGitCommitCommand), true);
    assert.equal(fixture.calls.some((args) => args.includes("push")), false);
    await workspace.release();
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});

test("fails closed on binary, oversized, or ambiguous staged scan results", async (context) => {
  const oversizedPatch = [
    "diff --git a/src/app.ts b/src/app.ts",
    "--- a/src/app.ts",
    "+++ b/src/app.ts",
    "@@ -0,0 +1 @@",
    `+${"x".repeat(8 * 1024 * 1024)}`,
    "",
  ].join("\n");
  const cases: Array<{
    name: string;
    options: StagedPublicationFixtureOptions;
  }> = [
    {
      name: "binary",
      options: { numstatOutput: "-\t-\tsrc/app.ts\0" },
    },
    {
      name: "oversized",
      options: { patchOutput: oversizedPatch },
    },
    {
      name: "ambiguous",
      options: { numstatOutput: "1\t0\tsrc/different.ts\0" },
    },
  ];

  for (const candidate of cases) {
    await context.test(candidate.name, async () => {
      const root = await mkdtemp(path.join(os.tmpdir(), "symphony-worker-publication-closed-"));
      const fixture = stagedPublicationGitMock(baseJob, "const safe = true;", candidate.options);
      const manager = new WorkspaceManager({
    gitExecutable: TEST_GIT_EXECUTABLE,
        root: path.join(root, "workspaces"),
        stateRoot: path.join(root, "state"),
        allowedRepositories: ["example/routeplanner"],
        publicationCanary: TEST_PUBLICATION_CANARY,
        runCommand: fixture.runCommand,
      });

      try {
        const workspace = await manager.prepare(baseJob, testCredentialProvider);
        fixture.markDirty();
        await assert.rejects(() => manager.finalize(workspace, baseJob, testCredentialProvider), WorkspaceError);
        assert.equal(fixture.calls.some(isGitCommitCommand), false);
        assert.equal(fixture.calls.some((args) => args.includes("push")), false);
        await workspace.release();
      } finally {
        await rm(root, { recursive: true, force: true });
      }
    });
  }
});

test("rejects successful finalization when no commit was produced", async () => {
  const root = await mkdtemp(path.join(os.tmpdir(), "symphony-worker-no-commit-"));
  const manager = new WorkspaceManager({
    gitExecutable: TEST_GIT_EXECUTABLE,
    root: path.join(root, "workspaces"),
    stateRoot: path.join(root, "state"),
    allowedRepositories: ["example/routeplanner"],
    publicationCanary: TEST_PUBLICATION_CANARY,
    runCommand: successfulGitMock(baseJob),
  });

  try {
    const workspace = await manager.prepare(baseJob, testCredentialProvider);
    await assert.rejects(
      () => manager.finalize(workspace, baseJob, testCredentialProvider),
      /without producing a commit/,
    );
    await workspace.release();
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});

test("fails closed when push fails or the remote branch head is ambiguous", async (context) => {
  for (const mode of ["push-fails", "remote-mismatch"] as const) {
    await context.test(mode, async () => {
      const root = await mkdtemp(path.join(os.tmpdir(), `symphony-worker-${mode}-`));
      const newHead = "b".repeat(40);
      let dirty = false;
      let head = baseJob.repository.baseSha;
      let verified = false;
      const manager = new WorkspaceManager({
    gitExecutable: TEST_GIT_EXECUTABLE,
        root: path.join(root, "workspaces"),
        stateRoot: path.join(root, "state"),
        allowedRepositories: ["example/routeplanner"],
        publicationCanary: TEST_PUBLICATION_CANARY,
        runCommand: async (command, args) => {
          const standard = await successfulGitMock(baseJob)(command, args);
          if (args.includes("status")) {
            return dirty ? " M src/app.ts\0" : "";
          }
          if (isGitCommitCommand(args)) {
            dirty = false;
            head = newHead;
            return "";
          }
          if (args.includes("HEAD^{commit}")) {
            return `${head}\n`;
          }
          if (args.includes("push") && mode === "push-fails") {
            throw new WorkspaceError("simulated push failure");
          }
          if (args.includes("ls-remote")) {
            verified = true;
            return `${mode === "remote-mismatch" ? "c".repeat(40) : head}\trefs/heads/${baseJob.branch}\n`;
          }
          return standard;
        },
      });

      try {
        const workspace = await manager.prepare(baseJob, testCredentialProvider);
        dirty = true;
        await assert.rejects(
          () => manager.finalize(workspace, baseJob, testCredentialProvider),
          mode === "push-fails" ? /simulated push failure/ : /could not be verified/,
        );
        assert.equal(verified, mode === "remote-mismatch");
        await workspace.release();
      } finally {
        await rm(root, { recursive: true, force: true });
      }
    });
  }
});

test("kills canceled, timed-out, and over-output subprocesses before returning", async () => {
  const root = await mkdtemp(path.join(os.tmpdir(), "symphony-worker-command-"));
  const sentinel = path.join(root, "late-write.txt");
  const descendantReady = path.join(root, "descendant-ready.txt");
  const descendantTrigger = path.join(root, "descendant-trigger.txt");
  const descendantSentinel = path.join(root, "descendant-late-write.txt");
  const controller = new AbortController();
  const canceled = runCommand(
    process.execPath,
    [
      "-e",
      "const fs=require('node:fs');setTimeout(()=>fs.writeFileSync(process.argv[1],'late'),5000);setInterval(()=>{},1000)",
      sentinel,
    ],
    { signal: controller.signal, timeoutMs: 10_000, outputLimitBytes: 10_000 },
  );
  setTimeout(() => controller.abort(new Error("test cancellation")), 25);

  try {
    await assert.rejects(() => canceled, /test cancellation/);
    await wait(350);
    await assert.rejects(() => access(sentinel));

    const treeController = new AbortController();
    const descendant = [
      "const fs=require('node:fs')",
      "fs.writeFileSync(process.argv[1],'ready')",
      "setInterval(()=>{if(fs.existsSync(process.argv[2]))fs.writeFileSync(process.argv[3],'late')},10)",
    ].join(";");
    const parent = [
      "const {spawn}=require('node:child_process')",
      `spawn(process.execPath,['-e',${JSON.stringify(descendant)},process.argv[1],process.argv[2],process.argv[3]],{stdio:'ignore'})`,
      "setInterval(()=>{},1000)",
    ].join(";");
    const tree = runCommand(
      process.execPath,
      ["-e", parent, descendantReady, descendantTrigger, descendantSentinel],
      { signal: treeController.signal, timeoutMs: 10_000, outputLimitBytes: 10_000 },
    );
    await waitForFile(descendantReady, 1_000);
    treeController.abort(new Error("tree cancellation"));
    await assert.rejects(() => tree, /tree cancellation/);
    await writeFile(descendantTrigger, "go");
    await wait(250);
    await assert.rejects(() => access(descendantSentinel));

    await assert.rejects(
      () => runCommand(
        process.execPath,
        ["-e", "process.stdout.write('x'.repeat(10000))"],
        { timeoutMs: 2_000, outputLimitBytes: 100 },
      ),
      /output limit/,
    );
    await assert.rejects(
      () => runCommand(
        process.execPath,
        ["-e", "setInterval(()=>{},1000)"],
        { timeoutMs: 25, outputLimitBytes: 100 },
      ),
      /timed out/,
    );
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});

function testHostname(): string {
  return os.hostname().trim().toLowerCase();
}

function workspaceLockPaths(stateRoot: string, workspaceKey: string): {
  lockPath: string;
  guardPath: string;
} {
  const lockName = createHash("sha256").update(workspaceKey.toLowerCase()).digest("hex");
  const lockRoot = path.join(stateRoot, "workspace-locks");
  return {
    lockPath: path.join(lockRoot, `${lockName}.lock`),
    guardPath: path.join(lockRoot, `${lockName}.guard`),
  };
}

function testWorkspaceLockRecord(
  workspaceRoot: string,
  workspaceKey: string,
  overrides: Partial<TestWorkspaceLockRecord> = {},
): TestWorkspaceLockRecord {
  return {
    version: 1,
    kind: "workspace-lock",
    ownerId: randomUUID(),
    workerInstanceId: randomUUID(),
    processStartedAt: new Date(Date.now() - 60 * 60_000).toISOString(),
    workspaceKey,
    jobId: "crashed-job",
    pid: 2_000_000_000,
    hostname: testHostname(),
    acquiredAt: new Date(Date.now() - 2 * TEST_LOCK_STALE_AFTER_MS).toISOString(),
    workspaceRoot: path.resolve(workspaceRoot),
    workspacePath: path.resolve(workspaceRoot, workspaceKey),
    ...overrides,
  };
}

async function writeTestWorkspaceLock(
  stateRoot: string,
  record: TestWorkspaceLockRecord,
  modifiedAtMs = Date.now() - 2 * TEST_LOCK_STALE_AFTER_MS,
): Promise<{ lockPath: string; serialized: string }> {
  const { lockPath } = workspaceLockPaths(stateRoot, record.workspaceKey);
  const serialized = `${JSON.stringify(record)}\n`;
  await mkdir(path.dirname(lockPath), { recursive: true });
  await writeFile(lockPath, serialized, { encoding: "utf8", mode: 0o600 });
  const modifiedAt = new Date(modifiedAtMs);
  await utimes(lockPath, modifiedAt, modifiedAt);
  return { lockPath, serialized };
}

type StagedPublicationFixtureOptions = {
  pathOutput?: string;
  numstatOutput?: string;
  patchOutput?: string;
  committedTreeOutput?: string;
};

function stagedPublicationGitMock(
  job: JobAssignment,
  addedContent: string,
  options: StagedPublicationFixtureOptions = {},
): {
  runCommand: ReturnType<typeof successfulGitMock>;
  calls: string[][];
  headSha: string;
  markDirty: () => void;
  markPrecommitted: () => void;
} {
  const stagedPath = "src/app.ts";
  const addedLines = addedContent.split("\n");
  const headSha = "b".repeat(40);
  const calls: string[][] = [];
  let dirty = false;
  let head = job.repository.baseSha;
  const patchOutput = options.patchOutput ?? [
    `diff --git a/${stagedPath} b/${stagedPath}`,
    `--- a/${stagedPath}`,
    `+++ b/${stagedPath}`,
    `@@ -0,0 +1,${addedLines.length} @@`,
    ...addedLines.map((line) => `+${line}`),
    "",
  ].join("\n");

  return {
    calls,
    headSha,
    markDirty: () => { dirty = true; },
    markPrecommitted: () => {
      dirty = false;
      head = headSha;
    },
    runCommand: async (command, args) => {
      calls.push(args);
      if (args.includes("HEAD^{tree}") && options.committedTreeOutput) {
        return `${options.committedTreeOutput}\n`;
      }
      if (args.includes("diff") && args.includes("--name-only")) {
        return options.pathOutput ?? `${stagedPath}\0`;
      }
      if (args.includes("diff") && args.includes("--numstat")) {
        return options.numstatOutput ?? `${addedLines.length}\t0\t${stagedPath}\0`;
      }
      if (args.includes("diff") && args.includes("--unified=0")) {
        return patchOutput;
      }
      if (args.includes("status")) {
        return dirty ? ` M ${stagedPath}\0` : "";
      }
      if (isGitCommitCommand(args)) {
        dirty = false;
        head = headSha;
        return "";
      }
      if (args.includes("HEAD^{commit}")) {
        return `${head}\n`;
      }
      if (args.includes("ls-remote")) {
        return `${head}\trefs/heads/${job.branch}\n`;
      }
      return successfulGitMock(job)(command, args);
    },
  };
}

function successfulGitMock(job: JobAssignment) {
  return async (_command: string, args: string[]): Promise<string> => {
    if (args.includes("init") && args.includes("--template=")) {
      await mkdir(path.join(args.at(-1)!, ".git", "objects"), { recursive: true });
    }
    if (args.includes("--git-common-dir")) {
      return ".git\n";
    }
    if (args.includes("get-url")) {
      return `${job.repository.cloneUrl}\n`;
    }
    if (args.includes(`${job.repository.baseSha}^{commit}`)) {
      return `${job.repository.baseSha}\n`;
    }
    if (args.includes("refs/symphony/fetched-default^{commit}")) {
      return `${job.repository.baseSha}\n`;
    }
    if (args.includes("write-tree") || args.includes("HEAD^{tree}")) {
      return `${"c".repeat(40)}\n`;
    }
    if (args.includes("HEAD^{commit}")) {
      return `${job.repository.baseSha}\n`;
    }
    if (args.includes("rev-list") && args.includes("--parents")) {
      const range = args.find((arg) => /^(?:[a-f0-9]{40}|[a-f0-9]{64})\.\.(?:[a-f0-9]{40}|[a-f0-9]{64})$/iu.test(arg));
      const [parent, commit] = range?.split("..") ?? [];
      return parent && commit ? `${commit} ${parent}\n` : "";
    }
    if (args.includes("cat-file") && args.includes("commit")) {
      const commit = args.at(-1) ?? "";
      return mockCommitObject(commit, job.repository.baseSha);
    }
    if (args.includes("--show-current")) {
      return `${job.branch}\n`;
    }
    if (args.includes("config") && args.includes("--name-only")) {
      return "core.repositoryformatversion\0remote.origin.url\0";
    }
    if (args.includes("--null") && args.includes("--list")) {
      return "core.repositoryformatversion\n0\0remote.origin.url\nhttps://github.com/example/routeplanner.git\0";
    }
    return "";
  };
}

function mockCommitObject(commit: string, parent: string, message = "Symphony test commit"): string {
  assert.match(commit, /^(?:[a-f0-9]{40}|[a-f0-9]{64})$/iu);
  assert.match(parent, /^(?:[a-f0-9]{40}|[a-f0-9]{64})$/iu);
  return [
    `tree ${"c".repeat(commit.length)}`,
    `parent ${parent}`,
    "author Symphony Test <symphony@example.test> 1787558400 +0000",
    "committer Symphony Test <symphony@example.test> 1787558400 +0000",
    "",
    message,
    "",
  ].join("\n");
}

function isGitCommitCommand(args: readonly string[]): boolean {
  return args.includes("commit") && !args.includes("cat-file");
}

function wait(milliseconds: number): Promise<void> {
  return new Promise((resolve) => setTimeout(resolve, milliseconds));
}

function isTestPathContained(root: string, candidate: string): boolean {
  const relative = path.relative(root, candidate);
  return relative !== "" && !relative.startsWith(`..${path.sep}`) && relative !== ".." && !path.isAbsolute(relative);
}

async function waitForFile(candidate: string, timeoutMs: number): Promise<void> {
  const deadline = Date.now() + timeoutMs;
  while (true) {
    try {
      await access(candidate);
      return;
    } catch {
      if (Date.now() >= deadline) {
        throw new Error(`Timed out waiting for ${candidate}`);
      }
      await wait(10);
    }
  }
}

function gitCredentialFill(environment: NodeJS.ProcessEnv): Promise<string> {
  return new Promise((resolve, reject) => {
    const child = spawn("git", ["-c", "credential.helper=", "credential", "fill"], {
      env: environment,
      shell: false,
      windowsHide: true,
      stdio: ["pipe", "pipe", "pipe"],
    });
    let output = "";
    const timeout = setTimeout(() => {
      child.kill("SIGKILL");
      reject(new Error("git credential fill timed out"));
    }, 2_000);
    child.stdout.setEncoding("utf8");
    child.stdout.on("data", (chunk: string) => { output += chunk; });
    child.once("error", reject);
    child.once("close", (code) => {
      clearTimeout(timeout);
      if (code === 0) {
        resolve(output);
      } else {
        reject(new Error(`git credential fill exited ${String(code)}`));
      }
    });
    child.stdin.end("protocol=https\nhost=github.com\npath=example/routeplanner.git\n\n");
  });
}
