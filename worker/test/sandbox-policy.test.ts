import assert from "node:assert/strict";
import { mkdtemp, mkdir, rm, writeFile } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import test from "node:test";

import {
  assertEmptyCodexUserConfig,
  assertWorkerRootsUnchanged,
  canonicalizeWorkerRoots,
  createPermissionProfile,
  permissionProfileOverridesForWorkspace,
  SandboxPolicyError,
  samePhysicalRootIdentity,
} from "../src/sandbox-policy.js";

test("generates a strict named permission profile without legacy sandbox configuration", () => {
  const profile = createPermissionProfile({
    codexHome: "C:\\symphony\\codex-home",
    environment: {
      CODEX_HOME: "C:\\symphony\\codex-home",
      Path: "C:\\Windows\\System32",
      NoDefaultCurrentDirectoryInExePath: "1",
      SystemRoot: "C:\\Windows",
      SYMPHONY_WORKER_TOKEN: "symw_v1_abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQ",
    },
    networkAccess: false,
    stateRoot: "C:\\symphony\\state",
    workspaceRoot: "C:\\symphony\\workspaces",
  });
  const config = profile.configOverrides.join("\n");

  assert.match(profile.name, /^symphony-worker-[a-f0-9]{24}$/u);
  assert.equal(profile.networkAccess, false);
  assert.match(config, /default_permissions="symphony-worker-/u);
  assert.match(config, /\.extends=":workspace"/u);
  assert.match(config, /":minimal"="read"/u);
  assert.match(config, /":root"="deny"/u);
  assert.match(config, /":workspace_roots"="write"/u);
  assert.match(config, /C:\\\\symphony\\\\state"="deny"/u);
  assert.match(config, /C:\\\\symphony\\\\codex-home"="deny"/u);
  assert.match(config, /network=\{enabled=false\}/u);
  assert.match(config, /approval_policy="never"/u);
  assert.match(config, /shell_environment_policy\.inherit="none"/u);
  assert.match(config, /windows\.sandbox="elevated"/u);
  assert.match(config, /PATH="C:\\\\Windows\\\\System32"/u);
  assert.match(config, /NoDefaultCurrentDirectoryInExePath="1"/u);
  assert.doesNotMatch(config, /CODEX_HOME|SYMPHONY_WORKER_TOKEN|sandbox_mode|sandbox_workspace_write/u);
});

test("binds each canonical run workspace as untrusted and denies Git executable shadows", () => {
  const profile = createPermissionProfile({
    codexHome: "C:\\symphony\\codex-home",
    environment: { NoDefaultCurrentDirectoryInExePath: "1", PATH: "C:\\Windows\\System32" },
    networkAccess: false,
    stateRoot: "C:\\symphony\\state",
    workspaceRoot: "C:\\symphony\\workspaces",
  });
  const overrides = permissionProfileOverridesForWorkspace(
    profile,
    "C:\\symphony\\workspaces\\routeplanner-job",
  ).join("\n");
  assert.match(overrides, /routeplanner-job"\.trust_level="untrusted"/u);
  for (const executable of ["git.com", "git.exe", "git.bat", "git.cmd"]) {
    assert.ok(overrides.includes(executable));
  }
});

test("selects shell environment names case-insensitively and rejects ambiguous variants", () => {
  const base = {
    codexHome: "C:\\symphony\\codex-home",
    networkAccess: false,
    stateRoot: "C:\\symphony\\state",
    workspaceRoot: "C:\\symphony\\workspaces",
  } as const;
  const profile = createPermissionProfile({
    ...base,
    environment: { ComSpec: "cmd.exe", Path: "safe-path", windir: "C:\\Windows" },
  });
  const config = profile.configOverrides.join("\n");
  assert.match(config, /COMSPEC="cmd\.exe"/u);
  assert.match(config, /PATH="safe-path"/u);
  assert.match(config, /WINDIR="C:\\\\Windows"/u);

  assert.throws(
    () => createPermissionProfile({ ...base, environment: { PATH: "one", Path: "two" } }),
    /Duplicate case-insensitive/u,
  );
});

test("rejects ambient CODEX_HOME capabilities and accepts only bounded worker state", async () => {
  const root = await mkdtemp(path.join(os.tmpdir(), "symphony-codex-home-policy-"));
  try {
    await writeFile(path.join(root, "config.toml"), "", "utf8");
    await writeFile(path.join(root, "auth.json"), "{}", "utf8");
    await writeFile(path.join(root, ".symphony-publication-canary"), "non-secret", "utf8");
    await mkdir(path.join(root, "sessions"));
    await assertEmptyCodexUserConfig(root);

    await mkdir(path.join(root, "skills"));
    await assert.rejects(() => assertEmptyCodexUserConfig(root), /unsupported ambient capability/u);
    await rm(path.join(root, "skills"), { recursive: true, force: true });
    await writeFile(path.join(root, "config.toml"), "sandbox_mode = \"danger-full-access\"", "utf8");
    await assert.rejects(() => assertEmptyCodexUserConfig(root), /must be empty/u);
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});

test("canonicalizes all roots, rejects overlap, and detects identity replacement", async () => {
  const root = await mkdtemp(path.join(os.tmpdir(), "symphony-root-identity-"));
  const codexHome = path.join(root, "codex");
  const stateRoot = path.join(root, "state");
  const workspaceRoot = path.join(root, "work");
  await Promise.all([mkdir(codexHome), mkdir(stateRoot), mkdir(workspaceRoot)]);
  try {
    const roots = await canonicalizeWorkerRoots({ codexHome, stateRoot, workspaceRoot });
    await assertWorkerRootsUnchanged(roots);
    await rm(stateRoot, { recursive: true, force: true });
    await mkdir(stateRoot);
    await assert.rejects(() => assertWorkerRootsUnchanged(roots), /changed after startup/u);

    await assert.rejects(
      () => canonicalizeWorkerRoots({ codexHome, stateRoot: codexHome, workspaceRoot }),
      SandboxPolicyError,
    );
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});

test("treats drive or volume aliases with equal filesystem identities as the same root", () => {
  assert.equal(
    samePhysicalRootIdentity(
      { dev: 42n, ino: 99n },
      { dev: 42n, ino: 99n },
    ),
    true,
  );
  assert.equal(
    samePhysicalRootIdentity(
      { dev: 42n, ino: 99n },
      { dev: 42n, ino: 100n },
    ),
    false,
  );
});
