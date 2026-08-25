import { createHash } from "node:crypto";
import { lstat, open, readdir, realpath, stat } from "node:fs/promises";
import path from "node:path";

const PROFILE_PREFIX = "symphony-worker-";
const SAFE_SHELL_ENVIRONMENT_NAMES = new Map([
  "COMSPEC",
  "LANG",
  "LC_ALL",
  "LC_CTYPE",
  "NoDefaultCurrentDirectoryInExePath",
  "PATH",
  "PATHEXT",
  "SSL_CERT_DIR",
  "SSL_CERT_FILE",
  "SYSTEMROOT",
  "TEMP",
  "TERM",
  "TMP",
  "TMPDIR",
  "WINDIR",
].map((name) => [name.toUpperCase(), name]));

export type PermissionProfile = {
  name: string;
  configOverrides: string[];
  filesystem: Readonly<Record<string, "deny" | "read" | "write">>;
  networkAccess: boolean;
};

export type PermissionProfileOptions = {
  codexHome: string;
  environment: Readonly<Record<string, string>>;
  networkAccess: boolean;
  stateRoot: string;
  workspaceRoot: string;
};

export type CanonicalWorkerRoots = {
  codexHome: string;
  stateRoot: string;
  workspaceRoot: string;
  identities: Readonly<Record<"codexHome" | "stateRoot" | "workspaceRoot", RootIdentity>>;
};

type RootIdentity = {
  dev: bigint;
  ino: bigint;
  path: string;
};

export class SandboxPolicyError extends Error {}

export async function canonicalizeWorkerRoots(options: {
  codexHome: string;
  stateRoot: string;
  workspaceRoot: string;
  interactiveCodexHome?: string;
}): Promise<CanonicalWorkerRoots> {
  const codexHome = await captureRoot(options.codexHome, "codexHome");
  const stateRoot = await captureRoot(options.stateRoot, "stateRoot");
  const workspaceRoot = await captureRoot(options.workspaceRoot, "workspaceRoot");
  assertDistinctPhysicalIdentity(workspaceRoot, stateRoot, "workspaceRoot", "stateRoot");
  assertDistinctPhysicalIdentity(workspaceRoot, codexHome, "workspaceRoot", "codexHome");
  assertDistinctPhysicalIdentity(stateRoot, codexHome, "stateRoot", "codexHome");
  assertSeparated(workspaceRoot.path, stateRoot.path, "workspaceRoot", "stateRoot");
  assertSeparated(workspaceRoot.path, codexHome.path, "workspaceRoot", "codexHome");
  assertSeparated(stateRoot.path, codexHome.path, "stateRoot", "codexHome");

  if (options.interactiveCodexHome) {
    try {
      const interactive = await captureRoot(options.interactiveCodexHome, "interactiveCodexHome");
      if (samePhysicalRootIdentity(codexHome, interactive) || pathsOverlap(codexHome.path, interactive.path)) {
        throw new SandboxPolicyError(
          "Dedicated CODEX_HOME resolves to or overlaps the interactive Codex profile",
        );
      }
    } catch (error) {
      if ((error as NodeJS.ErrnoException).code !== "ENOENT") {
        throw error;
      }
    }
  }

  return {
    codexHome: codexHome.path,
    stateRoot: stateRoot.path,
    workspaceRoot: workspaceRoot.path,
    identities: { codexHome, stateRoot, workspaceRoot },
  };
}

export async function assertWorkerRootsUnchanged(roots: CanonicalWorkerRoots): Promise<void> {
  for (const name of ["codexHome", "stateRoot", "workspaceRoot"] as const) {
    const current = await captureRoot(roots[name], name);
    const expected = roots.identities[name];
    if (!sameCanonicalIdentity(current, expected)) {
      throw new SandboxPolicyError(`Canonical worker ${name} changed after startup attestation`);
    }
  }
}

export async function assertEmptyCodexUserConfig(codexHome: string): Promise<void> {
  const canonicalHome = await realpath(codexHome);
  const allowedFiles = new Set([".symphony-publication-canary", "auth.json", "config.toml"]);
  const allowedDirectories = new Set(["sessions", "tmp"]);
  const entries = await readdir(canonicalHome, { withFileTypes: true });
  for (const entry of entries) {
    const entryPath = path.join(canonicalHome, entry.name);
    const metadata = await lstat(entryPath);
    if (metadata.isSymbolicLink()) {
      throw new SandboxPolicyError(`Dedicated CODEX_HOME contains a forbidden symbolic link: ${entry.name}`);
    }
    if (metadata.isFile() && allowedFiles.has(entry.name)) {
      continue;
    }
    if (metadata.isDirectory() && allowedDirectories.has(entry.name)) {
      continue;
    }
    throw new SandboxPolicyError(
      `Dedicated CODEX_HOME contains unsupported ambient capability or state: ${entry.name}`,
    );
  }
  const configPath = path.join(canonicalHome, "config.toml");
  try {
    const metadata = await lstat(configPath, { bigint: true });
    if (!metadata.isFile() || metadata.isSymbolicLink()) {
      throw new SandboxPolicyError("Dedicated CODEX_HOME config.toml must be absent or an empty regular file");
    }
    if (metadata.size !== 0n) {
      throw new SandboxPolicyError(
        "Dedicated CODEX_HOME config.toml must be empty; worker policy may not compose with ambient user capabilities",
      );
    }
    const handle = await open(configPath, "r");
    try {
      const current = await handle.stat({ bigint: true });
      if (!current.isFile() || current.size !== 0n || current.dev !== metadata.dev || current.ino !== metadata.ino) {
        throw new SandboxPolicyError("Dedicated CODEX_HOME config.toml changed during validation");
      }
    } finally {
      await handle.close();
    }
    const after = await lstat(configPath, { bigint: true });
    if (after.isSymbolicLink() || after.dev !== metadata.dev || after.ino !== metadata.ino || after.size !== 0n) {
      throw new SandboxPolicyError("Dedicated CODEX_HOME config.toml changed during validation");
    }
  } catch (error) {
    if ((error as NodeJS.ErrnoException).code !== "ENOENT") {
      throw error;
    }
  }
}

export function createPermissionProfile(options: PermissionProfileOptions): PermissionProfile {
  const stateRoot = canonicalConfigPath(options.stateRoot, "stateRoot");
  const codexHome = canonicalConfigPath(options.codexHome, "codexHome");
  const workspaceRoot = canonicalConfigPath(options.workspaceRoot, "workspaceRoot");
  assertSeparated(workspaceRoot, stateRoot, "workspaceRoot", "stateRoot");
  assertSeparated(workspaceRoot, codexHome, "workspaceRoot", "codexHome");
  const name = `${PROFILE_PREFIX}${createHash("sha256")
    .update(JSON.stringify([stateRoot, codexHome, workspaceRoot, options.networkAccess]))
    .digest("hex")
    .slice(0, 24)}`;
  const filesystem: Record<string, "deny" | "read" | "write"> = {
    ":minimal": "read",
    ":root": "deny",
    ":workspace_roots": "write",
    [stateRoot]: "deny",
    [codexHome]: "deny",
  };
  const shellEnvironment: Record<string, string> = {};
  const seenEnvironmentNames = new Set<string>();
  for (const [key, value] of Object.entries(options.environment)) {
    const normalized = key.toUpperCase();
    const outputName = SAFE_SHELL_ENVIRONMENT_NAMES.get(normalized);
    if (!outputName) {
      continue;
    }
    if (seenEnvironmentNames.has(normalized)) {
      throw new SandboxPolicyError(`Duplicate case-insensitive shell environment name: ${key}`);
    }
    seenEnvironmentNames.add(normalized);
    shellEnvironment[outputName] = value;
  }

  return {
    filesystem,
    name,
    networkAccess: options.networkAccess,
    configOverrides: [
      `approval_policy=${tomlString("never")}`,
      `default_permissions=${tomlString(name)}`,
      `permissions.${name}.extends=${tomlString(":workspace")}`,
      `permissions.${name}.filesystem=${tomlInlineTable(filesystem)}`,
      `permissions.${name}.network=${tomlInlineTable({ enabled: options.networkAccess })}`,
      `projects.${tomlKey(workspaceRoot)}.trust_level=${tomlString("untrusted")}`,
      `shell_environment_policy.inherit=${tomlString("none")}`,
      `shell_environment_policy.set=${tomlInlineTable(shellEnvironment)}`,
      `web_search=${tomlString("disabled")}`,
      `windows.sandbox=${tomlString("elevated")}`,
    ],
  };
}

export function permissionProfileOverridesForWorkspace(
  profile: PermissionProfile,
  canonicalWorkspace: string,
): string[] {
  const workspace = canonicalConfigPath(canonicalWorkspace, "canonicalWorkspace");
  const filesystem: Record<string, "deny" | "read" | "write"> = { ...profile.filesystem };
  for (const executable of ["git.com", "git.exe", "git.bat", "git.cmd"]) {
    const candidate = path.resolve(workspace, executable);
    if (path.dirname(candidate).toLowerCase() !== workspace.toLowerCase()) {
      throw new SandboxPolicyError("Git shadow deny path escaped the canonical workspace");
    }
    filesystem[candidate] = "deny";
  }
  return [
    `permissions.${profile.name}.filesystem=${tomlInlineTable(filesystem)}`,
    `projects.${tomlKey(workspace)}.trust_level=${tomlString("untrusted")}`,
  ];
}

export function tomlString(value: string): string {
  assertTomlText(value);
  return JSON.stringify(value);
}

function tomlKey(value: string): string {
  return /^[A-Za-z0-9_-]+$/u.test(value) ? value : tomlString(value);
}

function tomlInlineTable(values: Readonly<Record<string, string | boolean>>): string {
  return `{${Object.entries(values)
    .sort(([left], [right]) => left.localeCompare(right))
    .map(([key, value]) => `${tomlKey(key)}=${typeof value === "boolean" ? String(value) : tomlString(value)}`)
    .join(",")}}`;
}

function canonicalConfigPath(value: string, label: string): string {
  const resolved = path.resolve(value);
  assertTomlText(resolved);
  if (!path.isAbsolute(resolved)) {
    throw new SandboxPolicyError(`${label} must be absolute`);
  }
  return resolved;
}

function assertSeparated(left: string, right: string, leftLabel: string, rightLabel: string): void {
  const normalizedLeft = comparablePath(left);
  const normalizedRight = comparablePath(right);
  const leftPrefix = normalizedLeft.endsWith(path.sep) ? normalizedLeft : `${normalizedLeft}${path.sep}`;
  const rightPrefix = normalizedRight.endsWith(path.sep) ? normalizedRight : `${normalizedRight}${path.sep}`;
  if (
    normalizedLeft === normalizedRight ||
    normalizedLeft.startsWith(rightPrefix) ||
    normalizedRight.startsWith(leftPrefix)
  ) {
    throw new SandboxPolicyError(`${leftLabel} and ${rightLabel} must not overlap`);
  }
}

function pathsOverlap(left: string, right: string): boolean {
  const normalizedLeft = comparablePath(left);
  const normalizedRight = comparablePath(right);
  const leftPrefix = normalizedLeft.endsWith(path.sep) ? normalizedLeft : `${normalizedLeft}${path.sep}`;
  const rightPrefix = normalizedRight.endsWith(path.sep) ? normalizedRight : `${normalizedRight}${path.sep}`;
  return normalizedLeft === normalizedRight ||
    normalizedLeft.startsWith(rightPrefix) ||
    normalizedRight.startsWith(leftPrefix);
}

async function captureRoot(value: string, label: string): Promise<RootIdentity> {
  const requested = path.resolve(value);
  const requestedMetadata = await lstat(requested, { bigint: true });
  if (!requestedMetadata.isDirectory() || requestedMetadata.isSymbolicLink()) {
    throw new SandboxPolicyError(`${label} must be a real directory, not a file or reparse link`);
  }
  const canonical = await realpath(requested);
  const canonicalMetadata = await stat(canonical, { bigint: true });
  if (!canonicalMetadata.isDirectory()) {
    throw new SandboxPolicyError(`${label} canonical target is not a directory`);
  }
  if (requestedMetadata.dev !== canonicalMetadata.dev || requestedMetadata.ino !== canonicalMetadata.ino) {
    throw new SandboxPolicyError(`${label} changed or traversed a reparse boundary during canonicalization`);
  }
  return {
    dev: canonicalMetadata.dev,
    ino: canonicalMetadata.ino,
    path: canonical,
  };
}

function sameCanonicalIdentity(left: RootIdentity, right: RootIdentity): boolean {
  return comparablePath(left.path) === comparablePath(right.path) && left.dev === right.dev && left.ino === right.ino;
}

export function samePhysicalRootIdentity(
  left: Pick<RootIdentity, "dev" | "ino">,
  right: Pick<RootIdentity, "dev" | "ino">,
): boolean {
  return left.dev === right.dev && left.ino === right.ino;
}

function assertDistinctPhysicalIdentity(
  left: RootIdentity,
  right: RootIdentity,
  leftLabel: string,
  rightLabel: string,
): void {
  if (samePhysicalRootIdentity(left, right)) {
    throw new SandboxPolicyError(
      `${leftLabel} and ${rightLabel} resolve to the same physical directory`,
    );
  }
}

function comparablePath(value: string): string {
  return process.platform === "win32" ? value.toLowerCase() : value;
}

function assertTomlText(value: string): void {
  if (value.length === 0 || /[\u0000-\u001f\u007f]/u.test(value)) {
    throw new SandboxPolicyError("Codex policy values must be non-empty text without control characters");
  }
  for (let index = 0; index < value.length; index += 1) {
    const code = value.charCodeAt(index);
    if (code >= 0xd800 && code <= 0xdbff) {
      const next = value.charCodeAt(index + 1);
      if (next < 0xdc00 || next > 0xdfff) {
        throw new SandboxPolicyError("Codex policy values must contain valid Unicode scalar values");
      }
      index += 1;
    } else if (code >= 0xdc00 && code <= 0xdfff) {
      throw new SandboxPolicyError("Codex policy values must contain valid Unicode scalar values");
    }
  }
}
