import assert from "node:assert/strict";
import path from "node:path";
import test from "node:test";

import { ConfigError, loadConfig } from "../src/config.js";

test("loads a loopback development coordinator and normalized capabilities", () => {
  const config = loadConfig({
    SYMPHONY_COORDINATOR_URL: "http://127.0.0.1:4000/",
    SYMPHONY_WORKER_TOKEN: "worker-secret",
    SYMPHONY_WORKER_NAME: "mac-builder",
    SYMPHONY_WORKSPACE_ROOT: "./tmp/workspaces",
    SYMPHONY_WORKER_STATE_ROOT: "./tmp/state",
    SYMPHONY_CODEX_HOME: "./tmp/codex-worker",
    SYMPHONY_ALLOWED_GITHUB_REPOSITORIES: "Example/RoutePlanner, example/mobile-ios",
    SYMPHONY_WORKER_CAPABILITIES: " XCODE, ios,xcode, windows ",
    SYMPHONY_WORKER_MAX_CONCURRENCY: "1",
  });

  assert.equal(config.coordinatorUrl.href, "http://127.0.0.1:4000/");
  assert.equal(config.workerName, "mac-builder");
  assert.deepEqual(config.capabilities, ["ios", "windows", "xcode"]);
  assert.deepEqual(config.allowedRepositories, ["example/mobile-ios", "example/routeplanner"]);
  assert.equal(config.maxConcurrency, 1);
  assert.deepEqual(config.jobLimits, {
    activeProcessLimit: 64,
    cpuRatePercent: 50,
    jobMemoryBytes: 8 * 1_024 * 1_024 * 1_024,
    wallClockTimeoutMs: 30 * 60 * 1_000,
  });
});

test("requires singleton unattended execution so isolation failure is globally fatal", () => {
  assert.throws(
    () => loadConfig({
      SYMPHONY_COORDINATOR_URL: "https://symphony.home.arpa",
      SYMPHONY_WORKER_TOKEN: "worker-secret",
      SYMPHONY_CODEX_HOME: "./tmp/codex-worker",
      SYMPHONY_ALLOWED_GITHUB_REPOSITORIES: "example/routeplanner",
      SYMPHONY_WORKER_MAX_CONCURRENCY: "2",
    }),
    /must be exactly 1/u,
  );
});

test("rejects Docker capability for unattended workers", () => {
  assert.throws(
    () => loadConfig({
      SYMPHONY_COORDINATOR_URL: "https://symphony.home.arpa",
      SYMPHONY_WORKER_TOKEN: "worker-secret",
      SYMPHONY_CODEX_HOME: "./tmp/codex-worker",
      SYMPHONY_ALLOWED_GITHUB_REPOSITORIES: "example/routeplanner",
      SYMPHONY_WORKER_CAPABILITIES: "windows,docker",
    }),
    /may not advertise docker/u,
  );
});

test("rejects capability names outside the coordinator policy domain", () => {
  const base = {
    SYMPHONY_COORDINATOR_URL: "https://symphony.home.arpa",
    SYMPHONY_WORKER_TOKEN: "worker-secret",
    SYMPHONY_CODEX_HOME: "./tmp/codex-worker",
    SYMPHONY_ALLOWED_GITHUB_REPOSITORIES: "example/routeplanner",
  };

  for (const capabilities of ["ios:xcode", "xcode/16", `ios,${"a".repeat(101)}`]) {
    assert.throws(
      () => loadConfig({ ...base, SYMPHONY_WORKER_CAPABILITIES: capabilities }),
      /lowercase-compatible capability names/u,
    );
  }

  assert.throws(
    () => loadConfig({
      ...base,
      SYMPHONY_WORKER_CAPABILITIES: Array.from({ length: 33 }, (_value, index) => `cap-${index}`).join(","),
    }),
    /at most 32/u,
  );
});

test("loads bounded Windows Job Object resource controls", () => {
  const config = loadConfig({
    SYMPHONY_COORDINATOR_URL: "https://symphony.home.arpa",
    SYMPHONY_WORKER_TOKEN: "worker-secret",
    SYMPHONY_CODEX_HOME: "./tmp/codex-worker",
    SYMPHONY_ALLOWED_GITHUB_REPOSITORIES: "example/routeplanner",
    SYMPHONY_WORKER_JOB_ACTIVE_PROCESS_LIMIT: "12",
    SYMPHONY_WORKER_JOB_MEMORY_MB: "2048",
    SYMPHONY_WORKER_JOB_CPU_PERCENT: "25",
    SYMPHONY_WORKER_TURN_TIMEOUT_MS: "60000",
  });
  assert.deepEqual(config.jobLimits, {
    activeProcessLimit: 12,
    cpuRatePercent: 25,
    jobMemoryBytes: 2 * 1_024 * 1_024 * 1_024,
    wallClockTimeoutMs: 60_000,
  });
});

test("rejects ineffective or host-dangerous Windows Job Object controls", () => {
  const base = {
    SYMPHONY_COORDINATOR_URL: "https://symphony.home.arpa",
    SYMPHONY_WORKER_TOKEN: "worker-secret",
    SYMPHONY_CODEX_HOME: "./tmp/codex-worker",
    SYMPHONY_ALLOWED_GITHUB_REPOSITORIES: "example/routeplanner",
  };
  const invalid = [
    ["SYMPHONY_WORKER_JOB_ACTIVE_PROCESS_LIMIT", "0"],
    ["SYMPHONY_WORKER_JOB_ACTIVE_PROCESS_LIMIT", "7"],
    ["SYMPHONY_WORKER_JOB_ACTIVE_PROCESS_LIMIT", "257"],
    ["SYMPHONY_WORKER_JOB_MEMORY_MB", "127"],
    ["SYMPHONY_WORKER_JOB_MEMORY_MB", "32769"],
    ["SYMPHONY_WORKER_JOB_CPU_PERCENT", "9"],
    ["SYMPHONY_WORKER_JOB_CPU_PERCENT", "81"],
    ["SYMPHONY_WORKER_TURN_TIMEOUT_MS", "999"],
    ["SYMPHONY_WORKER_TURN_TIMEOUT_MS", "7200001"],
    ["SYMPHONY_WORKER_TURN_TIMEOUT_MS", "1.5"],
  ] as const;
  for (const [name, value] of invalid) {
    assert.throws(
      () => loadConfig({ ...base, [name]: value }),
      new RegExp(name, "u"),
    );
  }
});

test("rejects plaintext coordinator traffic outside loopback", () => {
  assert.throws(
    () =>
      loadConfig({
        SYMPHONY_COORDINATOR_URL: "http://192.168.1.50:4000",
        SYMPHONY_WORKER_TOKEN: "worker-secret",
        SYMPHONY_CODEX_HOME: "./tmp/codex-worker",
        SYMPHONY_ALLOWED_GITHUB_REPOSITORIES: "example/routeplanner",
      }),
    ConfigError,
  );
});

test("requires the coordinator token", () => {
  assert.throws(
    () => loadConfig({ SYMPHONY_COORDINATOR_URL: "https://symphony.home.arpa" }),
    /SYMPHONY_WORKER_TOKEN is required/,
  );
});

test("requires a dedicated Codex profile and explicit repository allowlist", () => {
  const base = {
    SYMPHONY_COORDINATOR_URL: "https://symphony.home.arpa",
    SYMPHONY_WORKER_TOKEN: "worker-secret",
    SYMPHONY_CODEX_HOME: "./tmp/codex-worker",
    SYMPHONY_ALLOWED_GITHUB_REPOSITORIES: "example/routeplanner",
  };

  assert.throws(() => loadConfig({ ...base, SYMPHONY_CODEX_HOME: undefined }), /SYMPHONY_CODEX_HOME is required/);
  assert.throws(
    () => loadConfig({ ...base, SYMPHONY_ALLOWED_GITHUB_REPOSITORIES: "../escape" }),
    /must contain owner\/repository/,
  );
  for (const name of [
    "JAVA_HOME",
    "NODE_OPTIONS",
    "NODE_PATH",
    "NODE_EXTRA_CA_CERTS",
    "npm_config_prefix",
    "LD_PRELOAD",
    "DYLD_INSERT_LIBRARIES",
    "DOTNET_STARTUP_HOOKS",
    "PYTHONPATH",
    "PATH",
    "COMSPEC",
  ]) {
    assert.throws(
      () => loadConfig({ ...base, SYMPHONY_CODEX_ALLOWED_ENV: name }),
      /unsupported for unattended workers/u,
    );
  }
});

test("rejects workspace roots that overlap worker state or the Codex profile", () => {
  const root = path.resolve("tmp", "isolated-worker-paths");
  const base = {
    SYMPHONY_COORDINATOR_URL: "https://symphony.home.arpa",
    SYMPHONY_WORKER_TOKEN: "worker-secret",
    SYMPHONY_ALLOWED_GITHUB_REPOSITORIES: "example/routeplanner",
  };
  const cases = [
    {
      workspaceRoot: path.join(root, "same"),
      stateRoot: path.join(root, "same"),
      codexHome: path.join(root, "codex"),
      expected: /WORKSPACE_ROOT and SYMPHONY_WORKER_STATE_ROOT/,
    },
    {
      workspaceRoot: path.join(root, "workspace"),
      stateRoot: path.join(root, "workspace", "private-state"),
      codexHome: path.join(root, "codex"),
      expected: /WORKSPACE_ROOT and SYMPHONY_WORKER_STATE_ROOT/,
    },
    {
      workspaceRoot: path.join(root, "state", "checkouts"),
      stateRoot: path.join(root, "state"),
      codexHome: path.join(root, "codex"),
      expected: /WORKSPACE_ROOT and SYMPHONY_WORKER_STATE_ROOT/,
    },
    {
      workspaceRoot: path.join(root, "same-codex"),
      stateRoot: path.join(root, "state"),
      codexHome: path.join(root, "same-codex"),
      expected: /WORKSPACE_ROOT and SYMPHONY_CODEX_HOME/,
    },
    {
      workspaceRoot: path.join(root, "workspace-codex"),
      stateRoot: path.join(root, "state"),
      codexHome: path.join(root, "workspace-codex", "profile"),
      expected: /WORKSPACE_ROOT and SYMPHONY_CODEX_HOME/,
    },
    {
      workspaceRoot: path.join(root, "codex-parent", "checkouts"),
      stateRoot: path.join(root, "state"),
      codexHome: path.join(root, "codex-parent"),
      expected: /WORKSPACE_ROOT and SYMPHONY_CODEX_HOME/,
    },
    {
      workspaceRoot: path.join(root, "workspace"),
      stateRoot: path.join(root, "state-codex"),
      codexHome: path.join(root, "state-codex", "profile"),
      expected: /WORKER_STATE_ROOT and SYMPHONY_CODEX_HOME/,
    },
    {
      workspaceRoot: path.join(root, "workspace"),
      stateRoot: path.join(root, "codex-state", "private"),
      codexHome: path.join(root, "codex-state"),
      expected: /WORKER_STATE_ROOT and SYMPHONY_CODEX_HOME/,
    },
  ];

  for (const candidate of cases) {
    assert.throws(
      () => loadConfig({
        ...base,
        SYMPHONY_WORKSPACE_ROOT: candidate.workspaceRoot,
        SYMPHONY_WORKER_STATE_ROOT: candidate.stateRoot,
        SYMPHONY_CODEX_HOME: candidate.codexHome,
      }),
      candidate.expected,
    );
  }
});

test("treats path casing as equivalent when checking overlap on Windows", { skip: process.platform !== "win32" }, () => {
  const root = path.resolve("tmp", "case-insensitive-worker-paths");
  assert.throws(
    () => loadConfig({
      SYMPHONY_COORDINATOR_URL: "https://symphony.home.arpa",
      SYMPHONY_WORKER_TOKEN: "worker-secret",
      SYMPHONY_WORKSPACE_ROOT: root.toUpperCase(),
      SYMPHONY_WORKER_STATE_ROOT: path.join(root.toLowerCase(), "state"),
      SYMPHONY_CODEX_HOME: path.join(path.dirname(root), "codex-profile"),
      SYMPHONY_ALLOWED_GITHUB_REPOSITORIES: "example/routeplanner",
    }),
    /WORKSPACE_ROOT and SYMPHONY_WORKER_STATE_ROOT/,
  );
});
