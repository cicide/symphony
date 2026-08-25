import { spawn } from "node:child_process";
import { mkdtemp, lstat, realpath, rm, stat, writeFile } from "node:fs/promises";
import path from "node:path";

const BASE_ENVIRONMENT_NAMES = new Map([
  "LANG",
  "LC_ALL",
  "LC_CTYPE",
  "PATH",
  "SystemRoot",
  "TEMP",
  "TERM",
  "TMP",
  "TMPDIR",
  "WINDIR",
].map((name) => [name.toUpperCase(), name] as const));
const SECRET_NAME = /(auth|cookie|credential|database_url|key|kubconfig|password|secret|ssh|token|webhook)/iu;
const GIT_VERSION = /^git version [0-9]+(?:\.[0-9A-Za-z-]+)+(?:\.windows\.[0-9]+)?$/u;
const MAX_VERSION_OUTPUT_BYTES = 4_096;
const VERSION_TIMEOUT_MS = 10_000;

type FileIdentity = {
  dev: bigint;
  ino: bigint;
  path: string;
  type: "directory" | "file";
};

export type TrustedCodexEnvironment = {
  environment: Record<string, string>;
  trustedGitExecutable: string;
  trustedGitVersion: string;
  identities: readonly FileIdentity[];
};

export type TrustedCodexEnvironmentOptions = {
  codexHome: string;
  stateRoot: string;
  workspaceRoot: string;
};

export class TrustedEnvironmentError extends Error {}

export async function codexEnvironment(
  env: NodeJS.ProcessEnv,
  options: TrustedCodexEnvironmentOptions,
): Promise<TrustedCodexEnvironment> {
  if (process.platform !== "win32") {
    throw new TrustedEnvironmentError(
      `Automated Codex launch-environment attestation is Windows-only; ${process.platform} is manual-handoff-only`,
    );
  }

  const selected = selectCaseInsensitiveEnvironment(env);
  const roots = await Promise.all([
    captureIdentity(options.workspaceRoot, "directory", "workspaceRoot"),
    captureIdentity(options.stateRoot, "directory", "stateRoot"),
    captureIdentity(options.codexHome, "directory", "CODEX_HOME"),
  ]);
  const configuredSystemRoot = selected.SystemRoot ?? selected.WINDIR;
  if (!configuredSystemRoot) {
    throw new TrustedEnvironmentError("Windows SystemRoot is required for unattended Codex");
  }
  const systemRoot = await captureIdentity(configuredSystemRoot, "directory", "SystemRoot");
  const pinnedSystemRoot = await captureIdentity("C:\\Windows", "directory", "pinned Windows system root");
  if (!samePath(systemRoot.path, pinnedSystemRoot.path) ||
      systemRoot.dev !== pinnedSystemRoot.dev || systemRoot.ino !== pinnedSystemRoot.ino) {
    throw new TrustedEnvironmentError(
      "SystemRoot does not match the coordinator-pinned C:\\Windows installation",
    );
  }
  if (selected.SystemRoot && !samePath(await realpath(selected.SystemRoot), systemRoot.path)) {
    throw new TrustedEnvironmentError("SystemRoot resolves inconsistently");
  }
  if (selected.WINDIR && !samePath(await realpath(selected.WINDIR), systemRoot.path)) {
    throw new TrustedEnvironmentError("WINDIR does not resolve to the pinned SystemRoot");
  }
  const comspec = await captureIdentity(
    path.join(systemRoot.path, "System32", "cmd.exe"),
    "file",
    "pinned COMSPEC",
  );
  const ambientComspec = uniqueEnvironmentValue(env, "COMSPEC");
  if (ambientComspec && !samePath(await realpath(ambientComspec), comspec.path)) {
    throw new TrustedEnvironmentError("Ambient COMSPEC differs from the pinned SystemRoot command processor");
  }

  const rawPath = selected.PATH;
  if (!rawPath) {
    throw new TrustedEnvironmentError("PATH is required for unattended Codex");
  }
  const pathIdentities: FileIdentity[] = [];
  const seenPathEntries = new Set<string>();
  for (const rawEntry of rawPath.split(";")) {
    const entry = rawEntry.trim();
    if (!entry || !path.win32.isAbsolute(entry)) {
      throw new TrustedEnvironmentError("Every Windows PATH entry must be non-empty and absolute");
    }
    const identity = await captureIdentity(entry, "directory", "PATH entry");
    if (roots.some((root) => pathsOverlap(identity.path, root.path))) {
      throw new TrustedEnvironmentError("Windows PATH may not overlap workspace, worker state, or CODEX_HOME");
    }
    const comparable = comparablePath(identity.path);
    if (seenPathEntries.has(comparable)) {
      throw new TrustedEnvironmentError("Windows PATH contains duplicate canonical directories");
    }
    seenPathEntries.add(comparable);
    pathIdentities.push(identity);
  }

  let trustedGit: FileIdentity | undefined;
  for (const entry of pathIdentities) {
    try {
      trustedGit = await captureIdentity(path.join(entry.path, "git.exe"), "file", "Git executable");
      break;
    } catch (error) {
      if ((error as NodeJS.ErrnoException).code !== "ENOENT") {
        throw error;
      }
    }
  }
  if (!trustedGit) {
    throw new TrustedEnvironmentError("PATH does not contain a trusted absolute git.exe");
  }
  const coordinatorApprovedGit = await captureIdentity(
    "C:\\Program Files\\Git\\cmd\\git.exe",
    "file",
    "coordinator-approved Git executable",
  );
  if (!samePath(trustedGit.path, coordinatorApprovedGit.path) ||
      trustedGit.dev !== coordinatorApprovedGit.dev || trustedGit.ino !== coordinatorApprovedGit.ino) {
    throw new TrustedEnvironmentError(
      "Bare Git does not resolve first to the coordinator-approved C:\\Program Files\\Git\\cmd\\git.exe",
    );
  }

  const isolatedHome = path.join(options.stateRoot, "profile");
  const environment: Record<string, string> = {
    ...selected,
    CI: "true",
    CODEX_HOME: options.codexHome,
    COMSPEC: comspec.path,
    GCM_INTERACTIVE: "Never",
    GIT_CONFIG_GLOBAL: path.join(options.stateRoot, "gitconfig"),
    GIT_CONFIG_NOSYSTEM: "1",
    GIT_NO_REPLACE_OBJECTS: "1",
    GIT_TERMINAL_PROMPT: "0",
    HOME: isolatedHome,
    NoDefaultCurrentDirectoryInExePath: "1",
    PATH: pathIdentities.map((entry) => entry.path).join(";"),
    PATHEXT: ".COM;.EXE;.BAT;.CMD",
    SystemRoot: systemRoot.path,
    USERPROFILE: isolatedHome,
    WINDIR: systemRoot.path,
  };
  const trustedGitVersion = (await runBounded(
    trustedGit.path,
    ["--version"],
    environment,
    systemRoot.path,
  )).trim();
  if (!GIT_VERSION.test(trustedGitVersion)) {
    throw new TrustedEnvironmentError("Pinned Git executable returned an invalid version response");
  }
  await assertCurrentDirectorySearchDisabled(
    trustedGit.path,
    trustedGitVersion,
    environment,
    options.workspaceRoot,
  );

  return {
    environment,
    trustedGitExecutable: trustedGit.path,
    trustedGitVersion,
    identities: Object.freeze([...roots, systemRoot, comspec, ...pathIdentities, trustedGit]),
  };
}

export async function assertTrustedCodexEnvironmentUnchanged(
  prepared: TrustedCodexEnvironment,
): Promise<void> {
  for (const expected of prepared.identities) {
    const current = await captureIdentity(expected.path, expected.type, "trusted launch path");
    if (!samePath(current.path, expected.path) || current.dev !== expected.dev || current.ino !== expected.ino) {
      throw new TrustedEnvironmentError("Trusted Codex launch path changed after startup attestation");
    }
  }
  const currentFirstGit = await firstGitExecutableFromPath(prepared.environment.PATH ?? "");
  if (!samePath(currentFirstGit.path, prepared.trustedGitExecutable)) {
    throw new TrustedEnvironmentError("Bare Git resolution changed after startup attestation");
  }
  const currentVersion = (await runBounded(
    prepared.trustedGitExecutable,
    ["--version"],
    prepared.environment,
    prepared.environment.SystemRoot ?? path.dirname(prepared.trustedGitExecutable),
  )).trim();
  if (currentVersion !== prepared.trustedGitVersion) {
    throw new TrustedEnvironmentError("Trusted Git version changed after startup attestation");
  }
}

async function firstGitExecutableFromPath(value: string): Promise<FileIdentity> {
  for (const entry of value.split(";")) {
    if (!entry) continue;
    try {
      return await captureIdentity(path.join(entry, "git.exe"), "file", "Git executable");
    } catch (error) {
      if ((error as NodeJS.ErrnoException).code !== "ENOENT") throw error;
    }
  }
  throw new TrustedEnvironmentError("Bare Git no longer resolves through the attested PATH");
}

export async function assertNoCurrentDirectoryGitShadows(workspace: string): Promise<void> {
  for (const executable of ["git.com", "git.exe", "git.bat", "git.cmd"]) {
    const candidate = path.resolve(workspace, executable);
    if (path.dirname(candidate).toLowerCase() !== path.resolve(workspace).toLowerCase()) {
      throw new TrustedEnvironmentError("Git shadow path escaped the canonical workspace");
    }
    try {
      await lstat(candidate);
    } catch (error) {
      if ((error as NodeJS.ErrnoException).code === "ENOENT") continue;
      throw error;
    }
    throw new TrustedEnvironmentError(
      `Workspace contains a forbidden current-directory executable shadow: ${executable}`,
    );
  }
}

async function assertCurrentDirectorySearchDisabled(
  trustedGit: string,
  expectedVersion: string,
  environment: Record<string, string>,
  workspaceRoot: string,
): Promise<void> {
  const directory = await mkdtemp(path.join(workspaceRoot, ".symphony-git-resolution-"));
  try {
    await writeFile(path.join(directory, "git.exe"), "this is deliberately not an executable\n", {
      encoding: "utf8",
      flag: "wx",
      mode: 0o600,
    });
    const bareVersion = (await runBounded(
      process.execPath,
      [
        "-e",
        "process.stdout.write(require('node:child_process').execFileSync('git',['--version'],{encoding:'utf8',windowsHide:true}))",
      ],
      environment,
      directory,
    )).trim();
    if (bareVersion !== expectedVersion) {
      throw new TrustedEnvironmentError("Bare git did not resolve to the pinned executable");
    }
    const absoluteVersion = (await runBounded(trustedGit, ["--version"], environment, directory)).trim();
    if (absoluteVersion !== bareVersion) {
      throw new TrustedEnvironmentError("Bare and absolute Git version attestations differ");
    }
  } finally {
    await rm(directory, { recursive: true, force: true });
  }
}

function selectCaseInsensitiveEnvironment(env: NodeJS.ProcessEnv): Record<string, string> {
  const selected: Record<string, string> = {};
  const seen = new Set<string>();
  for (const [name, value] of Object.entries(env)) {
    const normalized = name.toUpperCase();
    const outputName = BASE_ENVIRONMENT_NAMES.get(normalized);
    if (value === undefined || outputName === undefined || SECRET_NAME.test(name)) {
      continue;
    }
    if (seen.has(normalized)) {
      throw new TrustedEnvironmentError(`Duplicate case-insensitive Codex environment variable: ${name}`);
    }
    seen.add(normalized);
    selected[outputName] = value;
  }
  return selected;
}

function uniqueEnvironmentValue(env: NodeJS.ProcessEnv, requested: string): string | undefined {
  const matches = Object.entries(env).filter(
    ([name, value]) => value !== undefined && name.toUpperCase() === requested.toUpperCase(),
  );
  if (matches.length > 1) {
    throw new TrustedEnvironmentError(`Duplicate case-insensitive Windows environment variable: ${requested}`);
  }
  return matches[0]?.[1];
}

async function captureIdentity(
  requested: string,
  expectedType: FileIdentity["type"],
  label: string,
): Promise<FileIdentity> {
  if (!path.win32.isAbsolute(requested)) {
    throw new TrustedEnvironmentError(`${label} must be an absolute Windows path`);
  }
  const before = await lstat(requested, { bigint: true });
  if (before.isSymbolicLink()) {
    throw new TrustedEnvironmentError(`${label} may not be a symbolic link or junction`);
  }
  const canonical = await realpath(requested);
  const after = await stat(canonical, { bigint: true });
  const validType = expectedType === "directory" ? after.isDirectory() : after.isFile();
  if (!validType || before.dev !== after.dev || before.ino !== after.ino) {
    throw new TrustedEnvironmentError(`${label} changed, has the wrong type, or crossed a reparse boundary`);
  }
  return { dev: after.dev, ino: after.ino, path: canonical, type: expectedType };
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

function samePath(left: string, right: string): boolean {
  return comparablePath(left) === comparablePath(right);
}

function comparablePath(value: string): string {
  return path.resolve(value).toLowerCase();
}

function runBounded(
  executable: string,
  args: string[],
  environment: Record<string, string>,
  cwd: string,
): Promise<string> {
  return new Promise((resolve, reject) => {
    const child = spawn(executable, args, {
      cwd,
      env: environment,
      shell: false,
      stdio: ["ignore", "pipe", "pipe"],
      windowsHide: true,
    });
    const chunks: Buffer[] = [];
    let bytes = 0;
    let stderr = "";
    let settled = false;
    const finish = (error?: Error, code?: number): void => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      if (error) {
        reject(error);
      } else if (code !== 0) {
        reject(new TrustedEnvironmentError(`Trusted launch probe exited ${String(code)}: ${stderr.slice(0, 512)}`));
      } else {
        resolve(Buffer.concat(chunks).toString("utf8"));
      }
    };
    child.stdout.on("data", (chunk: Buffer) => {
      bytes += chunk.length;
      if (bytes > MAX_VERSION_OUTPUT_BYTES) {
        child.kill();
        finish(new TrustedEnvironmentError("Trusted launch probe exceeded its output bound"));
      } else {
        chunks.push(chunk);
      }
    });
    child.stderr.on("data", (chunk: Buffer) => {
      bytes += chunk.length;
      stderr += chunk.toString("utf8");
      if (bytes > MAX_VERSION_OUTPUT_BYTES) {
        child.kill();
        finish(new TrustedEnvironmentError("Trusted launch probe exceeded its output bound"));
      }
    });
    child.once("error", (error) => finish(error));
    child.once("exit", (code, signal) => finish(
      signal ? new TrustedEnvironmentError(`Trusted launch probe exited via ${signal}`) : undefined,
      code ?? 1,
    ));
    const timer = setTimeout(() => {
      child.kill();
      finish(new TrustedEnvironmentError("Trusted launch probe exceeded its deadline"));
    }, VERSION_TIMEOUT_MS);
    timer.unref();
  });
}
