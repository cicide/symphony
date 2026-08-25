# Local Symphony worker

This is the outbound Windows execution worker for the hardened local Symphony control plane. The
unattended v1 implementation runs only on Windows with a positively attested elevated Codex sandbox
and a native Job Object supervisor. macOS and Linux participate through manual Codex App
reservations and durable dashboard handoffs; they are not supported unattended worker platforms in
v1. The worker polls the coordinator and exposes no inbound listener. Plain HTTP is accepted only
when the coordinator host is exactly `localhost`, `127.0.0.1`, or `::1`. Use HTTPS for every LAN or
VPN connection, even when IPSec protects the route.

The worker accepts only structured, fenced job leases; confines checkouts beneath its workspace
root; creates only assigned `codex/*` branches; runs Codex through the official TypeScript SDK; and
renews the lease while work is active. It may fetch, edit, test, commit, push the assigned branch,
and report results. It does not merge, deploy, update secrets, or delete workspaces.

See the [local control-plane runbook](../docs/local-control-plane-runbook.md) for coordinator and
worker enrollment, and the [architecture decision](../docs/local-control-plane.md) for trust
boundaries.

## Prerequisites and install

- Windows 11 with the elevated Codex Windows sandbox available
- 64-bit Node.js 18 or newer; the exact running executable is used for Codex
- pnpm through Corepack
- A dedicated local standard-user OS account used only for this worker. It must not be a member of
  `Administrators`, `docker-users`, or another host-administration group, and no unrelated service or
  interactive session may run under it. The account exclusively owns the worker state, workspace,
  and Codex profile roots.
- A trusted 64-bit Git for Windows installed at exactly
  `C:\Program Files\Git\cmd\git.exe`, which must be the first `git.exe` found on `PATH`. Every `PATH`
  entry must resolve to a distinct absolute directory outside the workspace, worker state, and Codex
  profile; current-directory executable lookup is disabled and positively probed.
- Windows PowerShell 5.1 and its `Add-Type` compiler support for the hash-pinned native supervisor
- A coordinator-issued, per-worker token
- A dedicated local Codex profile authenticated on this machine

From `worker/`:

```text
corepack enable
pnpm install --frozen-lockfile
pnpm run check
pnpm test
```

## Dedicated Codex login

`SYMPHONY_CODEX_HOME` is required and must point to an existing directory dedicated to this worker.
The worker rejects the interactive user's default `~/.codex` directory. Set `CODEX_HOME` to the
same dedicated path only while running `pnpm exec codex login`, then confirm it with
`pnpm exec codex login status`. Do not copy or reuse the interactive Codex App profile.

Codex authentication stays machine-local and is not supplied by the coordinator. Depending on the
configured Codex credential store, the profile or the operating-system keychain contains the login.
If file storage is used, `auth.json` is a secret and must never be committed or copied into a worker
workspace. See the official [OpenAI Codex authentication documentation](https://developers.openai.com/codex/auth/).

## Configuration

The process reads its configuration from the inherited environment. It does **not** automatically
load `.env`; [`.env.example`](.env.example) is a placeholder inventory only.

Required settings:

- `SYMPHONY_COORDINATOR_URL`: absolute coordinator URL. Use HTTPS except for exact loopback HTTP.
  Credentials, query strings, and fragments are not allowed. A path prefix is preserved.
- `SYMPHONY_WORKER_TOKEN`: the credential issued for this worker. Keep it out of command history,
  files in the repository, logs, and Codex configuration.
- `SYMPHONY_CODEX_HOME`: absolute path to the existing, dedicated, locally authenticated Codex
  profile. It must differ from the user's default `~/.codex` path.
- `SYMPHONY_ALLOWED_GITHUB_REPOSITORIES`: comma-separated exact `owner/repository` entries. URLs,
  wildcards, and organization-wide grants are not accepted. Values are normalized case-insensitively.

Optional settings:

- `SYMPHONY_WORKER_NAME`: stable display name; defaults to the machine hostname.
- `SYMPHONY_WORKSPACE_ROOT`: contained checkout root; defaults to
  `~/symphony-workspaces`. Treat every child workspace as disposable build state, but note that the
  worker preserves rather than automatically deletes it. The workspace root may not equal, contain,
  or be contained by the worker state root or Codex home.
- `SYMPHONY_WORKER_STATE_ROOT`: private worker state; defaults to
  `~/.local-symphony-worker`. It contains workspace locks, an isolated Git config/home, empty hooks,
  and a static credential responder. Put it outside this repository and restrict it to the worker
  account.
- `SYMPHONY_WORKER_CAPABILITIES`: comma-separated capability tags. Values are trimmed, lowercased,
  and deduplicated. They must exactly match the operator-provisioned set; registration is rejected if
  the worker changes them locally. Provision only tools actually available on the machine, such as
  `windows`. The unattended v1 worker rejects `docker`; control-plane containers remain usable, but
  model commands may not control Docker Desktop or its host-administration named pipes. `macos`,
  `ios`, and `xcode` remain manual-handoff capabilities in v1 and must not be provisioned to this
  unattended worker.
- `SYMPHONY_WORKER_MAX_CONCURRENCY`: must be exactly `1` in unattended Windows v1; default `1`.
- `SYMPHONY_WORKER_POLL_INTERVAL_MS`: positive integer idle poll interval; default `2000`.
- `SYMPHONY_WORKER_REQUEST_TIMEOUT_MS`: positive integer coordinator request timeout; default
  `30000`.
- `SYMPHONY_WORKER_JOB_ACTIVE_PROCESS_LIMIT`: Windows Job Object process ceiling; default `64`,
  allowed range `8..256`.
- `SYMPHONY_WORKER_JOB_CPU_PERCENT`: Windows Job Object hard CPU-rate cap; default `50`, allowed
  range `10..80`.
- `SYMPHONY_WORKER_JOB_MEMORY_MB`: aggregate Windows Job Object memory ceiling in MiB; default
  `8192`, allowed range `128..32768`.
- `SYMPHONY_WORKER_TURN_TIMEOUT_MS`: wall-clock deadline for one supervised Codex command; default
  `1800000` (30 minutes), allowed range `1000..7200000`.

Workspace ownership locks contain bounded owner, process, worker-instance, host, root, and timestamp
metadata. After a crash, the worker recovers a lock only when its metadata and file modification time
are both at least five minutes old, every recorded path and identity still matches, the host is the
same, and the recorded PID is definitively absent. It then revalidates the preserved checkout's Git
identity, branch, base commit, configuration, and cleanliness before reuse; it never deletes the
workspace. Live PIDs, PID-reuse ambiguity, another host, malformed metadata, symbolic links/reparse
points, and an interrupted recovery guard remain fenced for explicit operator review. Stop all
workers that can reach the state root and verify that no run owns the workspace before removing one
specific unreconciled lock or guard; age alone is not proof that removal is safe. The five-minute
recovery threshold is intentionally fixed rather than controlled by an environment setting.

At each worker start, a fresh non-secret value is written atomically to
`SYMPHONY_CODEX_HOME/.symphony-publication-canary` and passed directly in worker memory to the
publication scanner; it is not placed in the child environment, logs, or coordinator messages.
After `git add --all` and before any commit or push, the worker scans staged added paths and added
diff lines only. It rejects the exact canary and high-confidence private-key, GitHub, OpenAI, Slack,
AWS, JWT, credential-bearing URL, provider-credential assignment, and Authorization-header forms
without returning the matched content. The scan permits at most 256 changed paths, 4096 bytes per
path, 250,000 added lines, and an 8 MiB patch, with a 30-second limit on each fixed Git operation.
Binary additions, oversized output, malformed diffs, mismatched path/stat records, invalid text
encoding, and other ambiguous scan results fail closed before commit and before a push credential is
requested. The worker also scans the immutable assigned-base-to-candidate-commit range, including a
clean commit produced directly by Codex, verifies a worker-created commit has the exact tree that was
scanned, and pushes the validated commit SHA rather than mutable `HEAD`. Ordinary short placeholders
and public-key material are not treated as credentials.

The fail-closed v1 policy deliberately does not auto-publish binary changes. Native iOS/Android jobs
that add or modify PNGs, app icons, asset catalogs containing binary payloads, archives, or other
non-text artifacts must stop at the manual handoff/owner-review boundary; they are not silently
exempted. A future binary path may use an explicitly approved type/size allowlist plus raw-byte
canary and credential inspection. For text changes rejected on size, split or redesign the artifact
so its staged additions are bounded and inspectable; do not disable the gate or place credentials in
fixtures.

Codex may inherit only these non-secret ambient names when present: `LANG`, `LC_ALL`, `LC_CTYPE`,
`PATH`, `SystemRoot`, `TEMP`, `TERM`, `TMP`, `TMPDIR`, and `WINDIR`. The worker resolves and identity-
pins `C:\Windows`, `cmd.exe`, every canonical `PATH` directory, and the exact first
`C:\Program Files\Git\cmd\git.exe`; it
rejects path overlap, duplicate case-insensitive variables, and changed identities or Git versions.
It supplies fixed `CI`, `CODEX_HOME`, `COMSPEC`, `GCM_INTERACTIVE`, `GIT_CONFIG_GLOBAL`,
`GIT_CONFIG_NOSYSTEM`, `GIT_NO_REPLACE_OBJECTS`, `GIT_TERMINAL_PROMPT`,
`NoDefaultCurrentDirectoryInExePath`, `PATHEXT`, and isolated `HOME` and `USERPROFILE` values. No
operator-defined pass-through variables are supported in v1 because Node/runtime injection variables
would execute before the model-command sandbox. The coordinator token and GitHub credentials are
never part of the Codex child environment.

At startup, the worker generates an exact named Codex permissions profile. It denies the filesystem
root, permits only Codex's minimal runtime reads, permits writes only under the canonical workspace
root, and explicitly denies both worker state and the dedicated Codex home. It inherits no ambient
shell environment or user exec-policy rules. The deterministic startup probe must prove that these
protected paths and a deliberately readable outside-workspace canary cannot be read, written,
truncated, deleted, or used as parents for new files; the trusted parent verifies their exact path
identity and contents remain unchanged. It separately attempts to create workspace hard links to
same-volume protected and readable outside canaries, and requires denial, an absent destination,
and unchanged sources. It also proves that project-local Codex configuration and a fake workspace
`git.exe` are ignored, the sandbox has a different Windows SID, direct process-memory inspection of
a trusted sentinel is denied, a detached model-controlled descendant cannot survive, and a network-
disabled sandbox cannot reach a trusted loopback listener. The sandbox separately attempts read,
write, and duplex access to every detected Docker, credential-agent, SSH/GPG, Codex, and password-
manager pipe plus a trusted parent-created pipe canary. Any inconclusive result stops before
registration.

After Codex has controlled a workspace, before every subsequent trusted Git
operation, both the TypeScript and native no-follow scans traverse the complete
workspace root, including `.git` objects, refs, logs, and other metadata,
without following links. They reject every reparse object and any regular file
whose NTFS link count is greater than one. A hard
link is not a reparse point and could otherwise make an outside file appear
inside the writable workspace. This conservative v1 rule also rejects
legitimate hard-link-based dependency layouts; configure build/package tools to
copy or reflink files, keep their hard-link stores outside the job, or use a
manual handoff. Do not weaken the scan for an ignored build directory.

Every Codex CLI process is atomically created inside a Windows Job Object with kill-on-close and an
explicit inherited-handle list. The Job Object applies the configured active-process, aggregate
memory, hard CPU-rate, and wall-clock ceilings. After a turn, the supervisor terminates the Job
Object, proves its active-process count is zero, and emits a one-use attestation bound to the exact
arguments, permission profile, and resource limits. The worker verifies that attestation before
acknowledging consumed coordination messages, staging or publishing work, requesting a push
credential, reporting completion, releasing the workspace, or claiming another job. Before every
turn it reruns the exact real-sandbox attestation, including all pipe access modes, and rejects any
pipe-inventory change. Restart and re-attest the worker after Docker Desktop, Codex, credential-agent,
SSH/GPG, or password-manager pipes are added, removed, or recreated.

Unattended v1 jobs must set `networkAccess` to false. Network-enabled model commands are rejected
until a coordinator-managed allowlisting proxy and its enforcement tests are implemented. Trusted
worker-owned HTTPS calls to the coordinator and trusted worker-owned GitHub transports remain
outside the Codex sandbox.

## Durable coordination context

When a run is claimed, PostgreSQL atomically freezes a bounded manifest of the
newest job and direct-prerequisite messages that fit the 100-message and 64 KiB
limits. The server restricts every page cursor, returned ID, and acknowledgement
to that frozen manifest. The worker receives the selection oldest-first and
rejects malformed, duplicate, oversized, or incomplete paging before labeling
the prompt block as untrusted project input. If older durable history was omitted, trusted prompt
metadata reports the candidate/selected/omitted counts and tells the agent to
ask the operator when the missing context matters. Messages created after the
snapshot wait for a later attempt; reclaiming a lease creates a new manifest.
The worker acknowledges only the manifest's exact message IDs and only after the
Codex turn is quiescent. A crash before that point leaves the durable rows
available; omitted rows are never acknowledged or deleted.

Manifest version 2 binds the ordered projection and hidden recipient with the
control plane's canonical, domain-separated SHA-256 digest. The coordinator
recomputes it and re-runs whole-projection secret screening before each page.
The worker additionally compares exact assembled encoded bytes for number-free
messages; numeric JSON does not preserve wire spelling after parsing, so those
messages rely on the authenticated coordinator digest together with the same
worker-side schema, count, duplicate, and 64 KiB checks.

The claim endpoint alone permits a response of at most 1.5 MiB because a valid
200,000-byte prompt can expand sixfold under JSON escaping before the 64 KiB
context and bounded envelope are added. Every other successful JSON response
retains the 256 KiB ceiling. The coordinator checks the exact encoded outer
claim against the same limit before sending it.

Dashboard messages are next-turn context. This worker does not interrupt an
already-running Codex SDK turn. Urgent intervention still requires draining or
revoking the worker through the authenticated operator surface.

## Repository credential broker

The worker never receives a long-lived GitHub credential in its configuration. Under the active
fenced lease it requests an on-demand `fetch` credential immediately before a default-branch fetch,
discards it, and requests a fresh `push` credential immediately before publication. Credentials
exist only in worker memory and the relevant Git child environment. The Git remote remains credential-free
HTTPS on `github.com`; helpers and hooks are disabled; no token is written to a URL, argument, Git
config, responder script, workspace, or log.

New workspaces are initialized without a credential. Every credentialed fetch, push, and
`ls-remote` instead runs against a freshly created bare transport under the worker-owned state
root, uses the reconstructed exact `https://github.com/<owner>/<repository>.git` URL, and never
reads the workspace `.git/config`. System and inherited Git configuration are disabled, proxy and
URL-rewrite inputs are stripped or overridden, and the ASKPASS responder answers only the expected
`x-access-token` prompt for that pinned GitHub repository. The private transport is deleted after
each bounded operation.

Publication is limited to the exact non-force refspec
`<scanned-commit-sha>:refs/heads/<assigned-codex-branch>`. After push, the worker queries that exact
remote ref through the same isolated transport and requires its SHA to equal the scanned local
commit before reporting success. A failed or ambiguous push fails the run.

For coordinator throttling, only a `Retry-After` delta of 1 through 3600 whole seconds is accepted.
The worker waits without hot-looping only when the delay fits both the current fenced lease and the
bounded mutation-delivery budget. HTTP 403 and 422 are not retried; transient network failures,
HTTP 408/425, and 5xx responses use bounded backoff.

## Windows PowerShell foreground pilot

The following uses placeholders and prompts for the worker token without echoing it. Adjust paths,
the exact repository, and capabilities for this machine.

```powershell
Set-Location Z:\symphony\worker
corepack enable
pnpm install --frozen-lockfile
pnpm run build

$env:SYMPHONY_COORDINATOR_URL = 'http://127.0.0.1:4000'
$env:SYMPHONY_WORKER_NAME = 'windows-routeplanner'
$env:SYMPHONY_WORKSPACE_ROOT = 'D:\symphony-workspaces'
$env:SYMPHONY_WORKER_STATE_ROOT = 'D:\symphony-worker-state'
$env:SYMPHONY_CODEX_HOME = 'D:\symphony-codex-worker'
$env:SYMPHONY_ALLOWED_GITHUB_REPOSITORIES = 'OWNER/REPOSITORY'
$env:SYMPHONY_WORKER_CAPABILITIES = 'route-planner,windows'
$env:SYMPHONY_WORKER_MAX_CONCURRENCY = '1'

New-Item -ItemType Directory -Force -Path $env:SYMPHONY_CODEX_HOME | Out-Null
$priorCodexHome = $env:CODEX_HOME
try {
  $env:CODEX_HOME = $env:SYMPHONY_CODEX_HOME
  pnpm exec codex login
  pnpm exec codex login status
} finally {
  if ($null -eq $priorCodexHome) { Remove-Item Env:CODEX_HOME -ErrorAction SilentlyContinue }
  else { $env:CODEX_HOME = $priorCodexHome }
}

$workerToken = Read-Host 'Coordinator-issued worker token' -AsSecureString
$env:SYMPHONY_WORKER_TOKEN = [System.Net.NetworkCredential]::new('', $workerToken).Password
try {
  pnpm start
} finally {
  Remove-Item Env:SYMPHONY_WORKER_TOKEN -ErrorAction SilentlyContinue
  $workerToken.Dispose()
}
```

## macOS and Linux participation

Do not run this unattended worker on macOS or Linux in v1. Reserve the job in the authenticated
dashboard, use the exact repository/base/branch constraints in its handoff package, perform the work
interactively in Codex App, and submit the resulting commit, draft PR, tests, decisions, and blockers
through the dashboard. The MacBook may reach the dashboard over the pfSense IPSec VPN only after the
coordinator has a trusted HTTPS name and certificate. Codex authentication and Apple signing
material remain on the Mac.

Keep the worker in this foreground terminal for the RoutePlanner pilot. Do not put credentials in a
plist, scheduled task, shell script, or service definition. Design and approve a machine-local
secret-store integration before installing a background service.

## Read-only preflight

Before starting `pnpm start` (which registers, heartbeats, and may claim work), verify:

1. `node --version`, `pnpm --version`, `git --version`, and `pnpm run check` succeed.
2. With temporary `CODEX_HOME` set to `SYMPHONY_CODEX_HOME`, `pnpm exec codex login status`
   confirms the intended local account or API-key mode.
3. The Codex home, state root, and workspace root are distinct absolute paths outside this checkout;
   the worker account owns them; and the Codex home is not the interactive default profile.
4. The coordinator URL is loopback HTTP or trusted HTTPS with no credentials, query, or fragment.
5. Every repository allowlist value is one exact `owner/repository` installed for the GitHub App.
6. Capabilities match installed tools and concurrency is `1`.
7. The capability set does not contain `docker`, and the four Job Object ceilings are appropriate for
   this shared machine.
8. Every eligible project sets Codex network access to false; network-enabled unattended jobs are
   rejected in v1.
9. The worker token is present only in the current protected process environment or approved local
   secret store.
10. The current OS identity is the dedicated worker account, is not a member of `Administrators` or
    `docker-users`, has no unrelated process/session, and exclusively owns the three configured
    roots. This host-account check is an owner-reviewed enrollment gate in v1; the daemon cannot
    safely remove group membership itself.
11. `Get-Command git.exe` resolves exactly to `C:\Program Files\Git\cmd\git.exe`, and every earlier
    `PATH` entry has been removed rather than merely trusted by name.

Starting `pnpm start` performs native compilation and the deterministic sandbox/Job Object preflight
before it registers. This may initialize Codex's elevated Windows sandbox and associated host
security state, so run it only after the owner approves that host-level preflight. Confirm successful
registration and heartbeat in the authenticated dashboard before making a Linear issue eligible.
