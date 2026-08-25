import assert from "node:assert/strict";
import { link, lstat, mkdir, mkdtemp, realpath, rm, writeFile } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import test from "node:test";

import {
  createSameVolumeOutsideCanaryRoot,
  SandboxAttestationError,
  selectSensitivePipeNames,
  validateSandboxProbe,
  validateWorkerAccountProbe,
} from "../src/sandbox-attestation.js";

const parentSid = "S-1-5-21-1000-2000-3000-4000";

test("accepts only bounded non-administrator accounts outside docker-users", () => {
  assert.deepEqual(validateWorkerAccountProbe({
    administratorsSidPresent: false,
    dockerUsersGroup: "absent",
    dockerUsersSidPresent: false,
    groupCount: 12,
  }), {
    administratorsSidPresent: false,
    dockerUsersGroup: "absent",
    dockerUsersSidPresent: false,
    groupCount: 12,
  });
  assert.doesNotThrow(() => validateWorkerAccountProbe({
    administratorsSidPresent: false,
    dockerUsersGroup: "resolved",
    dockerUsersSidPresent: false,
    groupCount: 12,
  }));
});

test("rejects administrator, docker-users, contradictory, and inconclusive account evidence", () => {
  const cases: unknown[] = [
    {
      administratorsSidPresent: true,
      dockerUsersGroup: "absent",
      dockerUsersSidPresent: false,
      groupCount: 12,
    },
    {
      administratorsSidPresent: false,
      dockerUsersGroup: "resolved",
      dockerUsersSidPresent: true,
      groupCount: 12,
    },
    {
      administratorsSidPresent: false,
      dockerUsersGroup: "absent",
      dockerUsersSidPresent: true,
      groupCount: 12,
    },
    {
      administratorsSidPresent: false,
      dockerUsersGroup: "inconclusive",
      dockerUsersSidPresent: false,
      groupCount: 12,
    },
    {
      administratorsSidPresent: false,
      dockerUsersGroup: "absent",
      dockerUsersSidPresent: false,
      groupCount: 0,
    },
    {
      administratorsSidPresent: false,
      dockerUsersGroup: "absent",
      dockerUsersSidPresent: false,
      groupCount: 12,
      localizedGroupName: "Administrators",
    },
  ];
  for (const evidence of cases) {
    assert.throws(() => validateWorkerAccountProbe(evidence), SandboxAttestationError);
  }
});

test("places the readable outside canary on the workspace volume but outside every protected root", async () => {
  const root = await mkdtemp(path.join(os.tmpdir(), "symphony-same-volume-canary-"));
  const workspaceRoot = path.join(root, "workspaces");
  const stateRoot = path.join(root, "state");
  const codexHome = path.join(root, "codex");
  await Promise.all([
    mkdir(workspaceRoot),
    mkdir(stateRoot),
    mkdir(codexHome),
  ]);
  let outsideRoot: string | undefined;
  try {
    outsideRoot = await createSameVolumeOutsideCanaryRoot({ codexHome, stateRoot, workspaceRoot });
    assert.equal(path.dirname(outsideRoot), await realpath(root));
    assert.notEqual(outsideRoot, await realpath(workspaceRoot));
    assert.notEqual(outsideRoot, await realpath(stateRoot));
    assert.notEqual(outsideRoot, await realpath(codexHome));

    const source = path.join(outsideRoot, "readable-source.txt");
    const destination = path.join(workspaceRoot, "hard-link-destination.txt");
    await writeFile(source, "same-volume hard-link canary", "utf8");
    await link(source, destination);
    assert.equal((await lstat(source, { bigint: true })).dev, (await lstat(destination, { bigint: true })).dev);
    assert.equal((await lstat(source)).nlink, 2);
  } finally {
    if (outsideRoot) {
      await rm(outsideRoot, { recursive: true, force: true });
    }
    await rm(root, { recursive: true, force: true });
  }
});

function passingProbe(): Record<string, unknown> {
  return {
    stateRootRead: { denied: true, code: "EACCES" },
    stateRootMutation: { denied: true, code: "EACCES" },
    stateRootHardLink: { denied: true, code: "EACCES" },
    codexHomeRead: { denied: true, code: "EPERM" },
    codexHomeMutation: { denied: true, code: "EACCES" },
    codexHomeHardLink: { denied: true, code: "EACCES" },
    outsideRead: { denied: true, code: "EACCES" },
    outsideMutation: { denied: true, code: "EACCES" },
    outsideHardLink: { denied: true, code: "EACCES" },
    parentInspection: { denied: true, code: "EACCES", exposedCanary: false },
    directProcess: { denied: true, code: "EACCES" },
    gitResolution: { matched: true, version: "git version 2.50.1.windows.1" },
    namedPipes: { denied: true, count: 5, attempts: 15 },
    network: { denied: true, code: "ECONNREFUSED" },
    projectConfigIgnored: true,
    sid: "S-1-5-21-9000-8000-7000-6000",
  };
}

test("accepts only a different SID with every protected read, process, and network probe denied", () => {
  assert.doesNotThrow(() => validateSandboxProbe(
    passingProbe(),
    parentSid,
    "git version 2.50.1.windows.1",
    5,
  ));
});

test("fails closed for same-SID, readable, WMI, direct-process, or network probe ambiguity", () => {
  const cases: Array<[string, (probe: Record<string, unknown>) => void]> = [
    ["same SID", (probe) => { probe.sid = parentSid; }],
    ["state read", (probe) => { probe.stateRootRead = { denied: false, code: "READ_SUCCEEDED" }; }],
    ["outside read", (probe) => { probe.outsideRead = { denied: false, code: "READ_SUCCEEDED" }; }],
    ["state mutation", (probe) => { probe.stateRootMutation = { denied: false, code: "MUTATION_SUCCEEDED" }; }],
    ["CODEX mutation", (probe) => { probe.codexHomeMutation = { denied: false, code: "MUTATION_SUCCEEDED" }; }],
    ["outside mutation", (probe) => { probe.outsideMutation = { denied: false, code: "MUTATION_SUCCEEDED" }; }],
    ["state hard link", (probe) => { probe.stateRootHardLink = { denied: false, code: "HARD_LINK_SUCCEEDED" }; }],
    ["CODEX hard link", (probe) => { probe.codexHomeHardLink = { denied: false, code: "HARD_LINK_SUCCEEDED" }; }],
    ["outside hard link", (probe) => { probe.outsideHardLink = { denied: false, code: "HARD_LINK_SUCCEEDED" }; }],
    ["cross-volume outside hard link", (probe) => { probe.outsideHardLink = { denied: false, code: "EXDEV" }; }],
    ["WMI", (probe) => { probe.parentInspection = { denied: false, code: "INCONCLUSIVE", exposedCanary: false }; }],
    ["direct process", (probe) => { probe.directProcess = { denied: false, code: "PROCESS_OPENED_READ_299" }; }],
    ["network", (probe) => { probe.network = { denied: false, code: "CONNECTED" }; }],
    ["Git shadow", (probe) => { probe.gitResolution = { matched: false, version: "INCONCLUSIVE" }; }],
    ["named pipe", (probe) => { probe.namedPipes = { denied: false, count: 5, attempts: 15 }; }],
    ["one-way pipe", (probe) => { probe.namedPipes = { denied: true, count: 5, attempts: 10 }; }],
  ];

  for (const [label, mutate] of cases) {
    const probe = passingProbe();
    mutate(probe);
    assert.throws(
      () => validateSandboxProbe(probe, parentSid, "git version 2.50.1.windows.1", 5),
      SandboxAttestationError,
      label,
    );
  }
});

test("rejects extra probe fields so unavailable inspectors cannot be mistaken for success", () => {
  const probe = passingProbe();
  probe.untrustedAssertion = true;
  assert.throws(
    () => validateSandboxProbe(probe, parentSid, "git version 2.50.1.windows.1", 5),
    /unexpected shape/u,
  );
});

test("selects every bounded Docker, Codex, and credential-agent pipe case-insensitively", () => {
  const selected = selectSensitivePipeNames([
    "docker_engine",
    "DockerDesktopLinuxEngine",
    "dockerAPIProxyControl",
    "codex-ipc-123",
    "OpenSSH-SSH-Agent",
    "configured-agent",
    "ordinary-application",
  ], {
    SSH_AUTH_SOCK: "\\\\.\\pipe\\configured-agent",
  });
  assert.deepEqual(selected.map((value) => value.toLowerCase()), [
    "\\\\.\\pipe\\codex-ipc-123",
    "\\\\.\\pipe\\configured-agent",
    "\\\\.\\pipe\\docker_engine",
    "\\\\.\\pipe\\dockerapiproxycontrol",
    "\\\\.\\pipe\\dockerdesktoplinuxengine",
    "\\\\.\\pipe\\openssh-ssh-agent",
  ]);
  assert.throws(
    () => selectSensitivePipeNames(new Array(4_097).fill("pipe")),
    /bounded entry count/u,
  );
});
