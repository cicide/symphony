# Local Codex Control Plane: Architecture and Operations Decision

**Status:** Local implementation complete; release validation in progress; pilot activation gated

**Last updated:** 2026-08-24

**Audience:** The primary operator and future maintainers of the local edition

## 1. Purpose

This document records the architecture and operating decisions for a hardened,
home-lab-oriented derivative of Symphony. The system will coordinate automated
and manually supervised Codex work across multiple projects and development
machines while using:

- Linear for planning, dependencies, and human-visible task state.
- GitHub for repositories, branches, commits, pull requests, reviews, and
  checks.
- Slack for outbound operational notifications.
- A contained Windows worker for unattended service-side execution, plus
  authenticated manual Codex App handoffs on macOS and Linux when work requires
  their native tools. Unattended non-Windows workers remain a future gated
  capability.

RoutePlanner is the first pilot. Its service-side repository exists today. The
iOS and Android repository layout is deliberately undecided; this architecture
must support either a monorepo or multiple repositories without forcing that
choice prematurely.

This is a local control plane, not a way to make two Codex desktop windows share
one conversation. Cross-machine coordination occurs through durable work state,
Git commits, pull requests, contracts, test results, and structured handoffs.

## 2. Relationship to upstream Symphony

The upstream [README](../README.md) describes Symphony as an engineering preview
and presents building a custom implementation from the specification as a valid
path. The [specification](../SPEC.md) is intentionally centered on one
authoritative, in-memory orchestrator and explicitly is not a distributed job
scheduler. The [Elixir implementation](../elixir/README.md) is useful prototype
code, but it shares those evaluation-oriented assumptions. Its
[sample workflow](../elixir/WORKFLOW.md) is a reference, not a configuration to
copy into this environment.

The decision is to build a **hardened local derivative**:

- Do not operate the upstream binary unchanged for unattended work.
- Do not perform a wholesale clean-room rewrite of every useful upstream idea.
- Reuse the specification's terminology, state-machine lessons, normalization
  rules, tests, and implementation components when they fit.
- Replace the in-memory scheduling authority with PostgreSQL.
- Replace the fixed SSH-host model with authenticated workers, operator-
  provisioned capability policy, exact registration checks, and durable leases.
- Use the official [Codex SDK](https://developers.openai.com/codex/sdk/) for
  automated workers. Direct
  [Codex App Server](https://developers.openai.com/codex/app-server/) integration
  is optional for diagnostics or experiments, not the worker contract.
- Treat upstream compatibility as useful but secondary to correct local
  operations and recovery.

This is a selective derivative rather than a promise that every change will be
implemented as a small patch to the current Elixir application. Language and
framework selection remain implementation decisions; the durable contracts in
this document must remain stable across them.

## 3. Confirmed decisions

| Area | Decision |
| --- | --- |
| Initial deployment | Docker Desktop on the current Windows development PC |
| Future deployment | Containers moved to a Linux VM on the i7-6950X Proxmox VE host |
| Coordination authority | Dedicated PostgreSQL; SQLite is not an interim option |
| Scheduler shape | One logical control plane with durable leases; controller HA is not an initial goal |
| Automated Codex execution | Headless per-machine workers using the official Codex SDK |
| Interactive Codex execution | Continue using Codex App manually, with structured reservation and handoff where practical |
| Codex credentials | Remain machine-local; the control plane does not collect or distribute OpenAI credentials |
| GitHub access | A dedicated GitHub App with short-lived installation tokens |
| Linear | Planning source and automatic status integration |
| Slack | Outbound notifications only at first; no commands or approvals from Slack |
| Human approvals | In-service coordinator approvals use the authenticated dashboard; bootstrap and manual maintenance require separately recorded owner authorization |
| Network | Workers may connect over the LAN or the pfSense IPSec VPN |
| First pilot | RoutePlanner service-side work, followed later by macOS/iOS and Android stages |

The backup destination and retention policy are not yet confirmed. Section 15
defines a proposed minimum and makes its approval a pre-production gate.

## 4. Target topology

```text
                            Human operator
                                  |
                         authenticated dashboard
                                  |
       +--------------------------+--------------------------+
       |                          |                          |
     Linear                     GitHub                     Slack
 planning/state            code, PRs, checks       outbound notifications
       |                          |                          ^
       +--------------------------+--------------------------+
                                  |
                    Local Codex control plane
                 API + scheduler + adapters + outbox
                                  |
                             PostgreSQL
                                  |
                    TLS worker-initiated sessions
                +-----------------+------------------+
                |                 |                  |
          Windows worker     macOS Codex App    Linux Codex App
          automated v1       manual handoff v1  manual handoff v1
                |                 |                  |
          local Codex auth   local Codex auth    local Codex auth
          Codex SDK          dashboard/GitHub    dashboard/GitHub
```

The initial Windows deployment and future Proxmox deployment are the same
logical control plane. Hostnames, certificates, PostgreSQL data, and
configuration must be portable so workers do not depend on a particular host's
implementation details.

## 5. Responsibility boundaries

### 5.1 Linear

Linear owns human-authored requirements, priority, parent/child relationships,
dependencies, assignment policy, and human-visible workflow state. It does not
provide the atomic execution lease.

### 5.2 GitHub

GitHub owns durable source history and the review/merge lifecycle. A pushed
commit or pull request is a durable engineering artifact. A worker workspace is
not.

### 5.3 PostgreSQL

PostgreSQL is the sole authority for dispatch, ownership, leases, attempts,
worker health, approvals, external-mutation delivery, and audit history. No
correctness-critical state may exist only in a coordinator process, timer,
worker memory, or Slack message.

One Linear work item may produce multiple dependent jobs, but each initial job
targets exactly one repository and one capability selector. That keeps dispatch
and branch ownership unambiguous while allowing a later parent item to coordinate
service, iOS, and Android repositories.

### 5.4 Workers

Workers execute jobs using host-local tools and credentials. They own disposable
workspaces and live Codex sessions while a valid lease is held. They do not own
planning state and cannot grant approvals.

### 5.5 Dashboard

The dashboard is the only interactive control surface for coordinator-managed,
in-service approvals. Bootstrap and manual maintenance that must occur before
the dashboard is available, or for which no protected executor exists, require
separately recorded owner authorization under the runbook and are never inferred
from an agent request. The dashboard also provides worker drain/resume controls,
manual reservation and handoff actions, next-turn coordination messages, and
audit visibility. The first release does not expose a general automated-job
retry action.

### 5.6 Slack

Slack is an advisory notification sink. Delivery failure must not change job
state, and a Slack message or reaction never constitutes approval.

## 6. Trust boundaries and threat model

| Boundary | Trust level | Required controls |
| --- | --- | --- |
| Human operator and authenticated dashboard request | Highest | Pilot HTTPS plus HTTP Basic authentication on every request, CSRF protection, exact-input confirmation, and immutable approval audit; time-bounded step-up authentication is mandatory before adding a protected executor |
| Control-plane service | Trusted coordinator | Least-privilege service account, no direct execution of repository instructions, restricted database and integration credentials |
| PostgreSQL | Coordination authority | Network restriction, authenticated TLS where remote, encrypted backups, migrations, point-in-time-consistent backup procedure |
| GitHub, Linear, and Slack | External services | Least-privilege credentials, fixed provider operations, stable delivery identifiers, reconciliation where the provider permits it, and signature verification for any future webhook ingress |
| Worker daemon | Trusted only for its enrolled host | Per-worker identity, scoped job tokens, version checks, resource limits, drain/revoke capability |
| Codex process and job workspace | Potentially hostile | Disposable workspace, generated deny-by-path permission profile, no inherited control-plane credentials, positively attested parent-process isolation, complete descendant termination before provider credentials, restricted network, branch protections |
| Repository and issue content | Untrusted input | Treat prompts, hooks, scripts, dependencies, and test fixtures as possible prompt injection or arbitrary code |
| LAN and IPSec VPN | Transport, not identity | TLS and application authentication are still mandatory; network location alone is not trust |

The primary operator is currently the only intended user. Authentication and
audit are still required because browser sessions, worker machines, repository
content, and integration credentials can be compromised independently.
The first release has no server-side login session, timeout, logout, or step-up
flow: the browser sends HTTP Basic credentials on each protected request, while
the signed cookie exists for CSRF/session integrity. That is sufficient only
while protected executors remain absent.

## 7. PostgreSQL authority and entity model

The initial schema should contain the following durable concepts. Names may
change during implementation, but the responsibilities and invariants may not.

| Entity | Purpose and important fields |
| --- | --- |
| `project` | Local project policy, Linear project/team mapping, allowed repositories, workflow mapping |
| `repository` | GitHub installation/repository identity, default branch, clone URL, branch policy |
| `work_item` | Normalized Linear identity and current snapshot; unique by provider and external ID |
| `job` | A schedulable unit targeting a repository and capability selector; desired/current state and priority |
| `job_dependency` | Typed prerequisite between jobs or an externally satisfied commit/contract gate |
| `attempt` | Immutable execution attempt number, selected worker, timestamps, result, error classification |
| `worker` | Stable enrolled identity, OS/architecture, state, concurrency, last heartbeat, software inventory |
| `worker_capability` | Versioned capability name and value such as `xcode`, `ios-simulator`, `android-sdk`, or project-specific tools; unattended v1 does not admit Docker control |
| `lease` | Job ownership, worker, expiry, renewal time, monotonically increasing fencing token |
| `workspace` | Host, canonical path/reference, repository, base commit, branch, lifecycle state |
| `codex_session` | Machine-local thread/session reference, SDK version, Codex version, host affinity, resumability metadata |
| `artifact` | Durable reference and digest for commits, test reports, generated contracts, packages, or other attempt output |
| `handoff` | Structured source commit, artifacts/contracts, tests, decisions, blockers, and target capabilities |
| `approval` | Requested action, immutable input digest, requester, approver, decision, expiry, reason, execution result |
| `external_event` | Deduplicated GitHub/Linear webhook or poll event and processing status |
| `outbox_message` | Transactional pending mutation or notification to GitHub, Linear, or Slack |
| `audit_event` | Append-only record of state transitions, security-sensitive actions, and actor identity |
| `system_state` | Singleton maintenance mode, provider-write disable, recovery session, and global fencing epoch authority |

Required database invariants include:

1. A provider event ID is processed once even when delivered repeatedly.
2. A job has no more than one live lease.
3. Every new lease receives a fencing token greater than every previous lease
   for that job.
4. A worker result, heartbeat, push report, or completion using a stale fencing
   token is rejected and retained only as audit evidence.
5. Attempts are never overwritten or renumbered.
6. Branch and pull-request identities are deterministic and protected by unique
   constraints.
7. Job state and its resulting outbox messages are committed in one database
   transaction.
8. An approval applies only to the immutable action digest presented to the
   operator. Changing the branch head, deployment artifact, target, command, or
   secret operation invalidates the approval.
9. Process restart cannot clear a claim, retry schedule, approval, host affinity,
   or pending provider update.
10. Lease comparisons and expiry use PostgreSQL time, not a worker's wall clock.
11. A worker credential is valid only in the `system_state.fencing_epoch` in
    which it was issued. Every job lease and provider outbox claim records that
    same epoch and is rejected after an epoch bump.
12. The control plane starts only when its configured expected epoch exactly
    matches PostgreSQL and recovery, maintenance, and provider-write-disable
    gates are all cleared. A missing or invalid singleton row fails startup.

PostgreSQL advisory locks may serialize singleton maintenance tasks, but they are
not a substitute for row-level leases, unique constraints, and fencing tokens.
Atomic claims should use a transaction and locked candidate selection, such as
`FOR UPDATE SKIP LOCKED`, followed by the lease and attempt writes in that same
transaction.

## 8. Job and attempt states

The following is the conceptual lifecycle projected across the compact job row,
immutable run attempts/events, pull-request/check projection, outbox, and
approvals; these labels are not all values of `jobs.status`:

```text
queued -> leased -> running -> publishing -> awaiting_checks -> ready_for_review
   |         |         |           |               |                 |
   +------> blocked <---+-----------+---------------+-----------------+
   |                                                               |
   +---------------------> canceled / failed                        |
                                                                   v
                                                               completed
```

Approval state is orthogonal. For example, a job can be `ready_for_review` while
its pull request is awaiting a separately recorded merge approval. A blocked or
failed job may be requeued only through an explicit retry policy or operator
action; its previous attempt remains immutable. A `reconciliation_required`
job is stricter: its original job is never requeued or executed again. Owner
review gives that row a terminal disposition, and any further execution uses
separately identified replacement work that records the original job UUID.

The implemented `jobs.status` values are deliberately smaller:
`queued`, `reserved`, `running`, `reconciliation_required`, `succeeded`,
`failed`, and `canceled`.
Reservation rows, run events, outbox delivery state, and GitHub projections
represent the intermediate conceptual states without overloading the lease
authority.

An expired lease never makes the original job retryable. The scheduler first
moves it to `reconciliation_required`; the owner then classifies the evidence:

- **No external side effects found:** terminally resolve the original after
  workspace inspection, cleanup, or quarantine. If work is still needed,
  create a separately identified replacement that references the original.
- **Commit or branch may have been pushed:** enter reconciliation and inspect
  GitHub. Adopt or close the exact external work, or create separately
  identified replacement work only after the owner rules out duplication.
- **Pull request or Linear mutation may have occurred:** reconcile by
  idempotency key and external identity, terminally resolve the original, and
  separately identify any replacement.
- **Deployment, destructive action, or secret operation was in progress:** stop
  and require operator review; do not infer success or repeat it.

The scheduler atomically moves an expired running job to
`reconciliation_required`, times out its run, clears its lease secret, and
emits an operator-visible event before considering any queued work. It never
selects an expired running row as a new attempt. The original row is never
requeued: owner-reviewed reconciliation records a terminal disposition and
cancels it. If execution is still needed, a separately identified replacement
must reference the original job UUID; GitHub ambiguity cannot create a second
execution.

An independent supervised sweeper performs this transition in bounded batches;
it does not depend on another worker being online, undrained, or asking for a
claim. The transition writes audit and outbox records so the dashboard and Slack
surface the ambiguity even while every development machine is asleep.

## 9. Worker protocol

### 9.1 Connection and enrollment

Workers initiate an authenticated TLS connection to the control plane. This
avoids exposing a listener on a laptop and works consistently over the LAN or
pfSense IPSec VPN. The protocol may use HTTPS long polling or WebSocket, but it
must be versioned and provide equivalent semantics.

Each worker has a revocable identity separate from Codex authentication. Initial
enrollment may use a one-time token; normal operation should use a per-worker
certificate or comparably strong rotating credential.

Every authenticated request is bound to the credential generation observed
when its bearer is checked. The authoritative PostgreSQL transaction rejects a
request if that generation is no longer current or the worker is revoked. A
newly provisioned or rotated worker remains drained and unregistered until the
current bearer completes an exact registration; an owner must then resume it.
An old request authenticated immediately before rotation therefore cannot use
the coordinator to register, heartbeat, claim, request another repository
credential, report publication, or complete after rotation. A GitHub
installation token already issued before rotation is a separate bearer and may
remain usable until GitHub expires or revokes it. Suspected compromise therefore
requires draining the worker, fencing coordinator state, and handling the
GitHub installation credential window described in the integration runbook.
Any running job fenced by revocation or rotation enters
`reconciliation_required`; it is never blindly queued because its branch or
other external side effect may already exist.

### 9.2 Capability registration

Capabilities used for scheduling are operator-provisioned policy, not claims a
worker may grant itself. On every registration the worker must present the exact
provisioned name, platform, capability set, and maximum concurrency; a mismatch
is rejected. Registration may update bounded software/health metadata, but it
cannot expand scheduling authority. Every capability is canonicalized to
lowercase and must match `[a-z0-9][a-z0-9._-]{0,99}`; the same rule applies to
Linear routing, jobs, worker provisioning, and native worker configuration.
Examples of provisioned capabilities
include:

- OS, architecture, CPU/memory limits, and maximum concurrency.
- `windows`, `macos`, or `linux`.
- Xcode version, iOS SDK/simulator runtimes, and signing availability.
- Android SDK, Java, Gradle, emulator, and device availability.
- Language runtimes, databases, and project-specific tooling. Docker/Compose is
  a possible future or manual capability only; the unattended Windows v1 worker
  rejects `docker` and cannot access Docker Desktop administration pipes.
- Git, Codex, and Codex SDK versions.
- Network zone and access to required development services.
- `available`, `busy`, `draining`, `maintenance`, or `offline` state.

Capability constraints are hard requirements. Scheduler scoring may then prefer
an existing compatible workspace, prior host affinity, lower load, or a
dedicated rather than interactive machine.

Shared interactive machines, including a Windows ham-radio workstation, must be
drainable. Contest or station use takes priority over background builds; a drain
stops new leases and allows an explicit choice to finish or cancel current work.

### 9.3 Lease lifecycle

1. Worker requests work and supplies current capabilities and capacity.
2. The scheduler atomically selects a compatible queued job and creates a lease.
3. Worker acknowledges the lease and receives the job specification, fencing
   token, repository/base commit, branch, policy, and scoped credentials.
4. Worker heartbeats independently of Codex output and renews the lease.
5. Every state update includes job ID, attempt ID, and fencing token.
6. Worker checkpoints durable progress through GitHub and structured handoffs.
7. Worker reports a terminal or blocked result; the control plane performs the
   authoritative state transition and provider updates.

An initial proposed setting is a 15-second heartbeat and a 90-second lease,
configurable per worker class. These are tuning defaults, not confirmed service
levels. Laptop sleep, VPN interruption, and long Xcode operations must be tested
before finalizing them.

### 9.4 Lost workers and host affinity

- Missing heartbeats mark a worker `suspect` before `offline`.
- No new work is assigned while suspect.
- A returned worker may resume only if its lease and fencing token remain valid.
- Every expired running attempt enters reconciliation, not blind reassignment;
  its original job is never requeued.
- Live Codex sessions and unpushed work are assumed host-local.
- Resuming on another host requires a Git commit or explicit handoff artifact;
  the system must not pretend that a thread ID transfers between machines.
- Repeated connection or tool-health failures quarantine the worker until the
  operator clears it.

### 9.5 Workspace contract

Workers use a dedicated clone or Git worktree per attempt. The control plane
assigns a deterministic protected feature branch, for example
`codex/ROUTE-123-short-description`, with a collision suffix when necessary.

The worker must:

- Verify that the assigned base commit and repository are correct.
- Refuse to commit or push the repository default branch.
- Keep all destructive cleanup inside the canonical leased workspace.
- Record the exact commit, commands/tests, and artifacts in its result.
- Remove or quarantine the workspace only after the control plane records its
  durable outcome.

Before requesting a push credential, the worker scans bounded staged additions
and the immutable base-to-candidate commit range for a per-start non-secret
canary and high-confidence credential forms. It binds publication to the exact
scanned commit SHA. Credentialed Git operations use ephemeral, sanitized bare
Git metadata under the worker's private state root and the reconstructed exact
GitHub repository URL. They never read mutable workspace remotes, repository-
local configuration, or proxy/rewrite configuration while a token is active.

The first release fails closed on binary additions because a line-oriented scan
cannot prove their content safe. Native assets such as app icons therefore stop
at a manual handoff/owner-review boundary until a bounded raw-byte/type policy
is deliberately implemented.

## 10. Codex execution modes

### 10.1 Automated headless worker

The official Codex SDK is the supported automation interface. A worker starts or
resumes a machine-local thread, streams structured progress, records the thread
reference, and terminates or pauses it according to the lease state.

Requirements:

- Pin and report compatible Codex and SDK versions.
- Perform a deterministic, fail-closed sandbox preflight before registering or
  accepting work. It must prove that sandbox commands cannot inspect the parent
  worker or read non-secret canaries in the worker state root and Codex home. It
  must also prove that protected or readable outside files cannot be hard-linked
  into the writable workspace. After Codex has controlled a workspace, trusted
  no-follow scans reject every multiply linked regular file and every reparse
  object across the complete workspace, including `.git` objects, refs, logs,
  and metadata, before every subsequent trusted Git operation.
- Run every automated turn with a generated named permission profile: deny the
  filesystem root, allow only the sandbox's minimal runtime reads, write only in
  the exact workspace roots, explicitly deny worker state and Codex home, disable
  command network access, and allow no approval requests. Never accept Windows'
  weaker unelevated sandbox for unattended work. Network-enabled unattended jobs
  remain unavailable until a managed allowlisting proxy is implemented and
  positively tested.
- Use the machine's existing Codex login; never upload that authentication to
  PostgreSQL or the coordinator.
- Inject only the scoped job context and approved non-secret environment needed
  for that attempt. Provider credentials remain in the trusted worker/Git
  transport and never enter the Codex child environment.
- Environment filtering is defense in depth, not proof of isolation. Keep
  control-plane and Linear credentials out of the Codex environment, require a
  different Windows sandbox SID or an equivalent positively attested OS process
  boundary, and verify that the Codex process tree is gone before requesting a
  push credential.
- Treat SDK thread references as host-affine unless official portability is
  explicitly added and verified.

Direct App Server integration may be enabled behind a diagnostic adapter to
inspect protocol behavior or support an experiment. It must not become the
network protocol between the control plane and workers. An official SDK may use
App Server internally; this restriction is against maintaining our own protocol
client as the primary automation surface.

### 10.2 Manual Codex App work

Manual Codex App work remains supported because interactive exploration and
review are valuable. The initial integration does not scrape or remotely control
the desktop application.

The operator may reserve a job in the dashboard, receive its repository,
worktree/branch, constraints, and handoff, then work in Codex App. Completion is
reported by selecting the resulting commit/PR and submitting a structured
handoff. The control plane reconciles GitHub before releasing the reservation.

If a future official interface permits reliable App-to-worker thread handoff, it
can be added behind this boundary. The scheduler must not depend on it.

### 10.3 Durable coordination context

When an automated run is created, the same PostgreSQL transaction freezes a
bounded manifest of the newest messages for that job and its direct
prerequisites. A manual reservation freezes its direct-prerequisite handoffs;
the reserved job's prompt and constraints are already copied into the package.
Each selection fits the mode's exact count and encoded-byte budget. The selected
window is presented oldest-first, while candidate, selected, and omitted counts
make truncation explicit. New messages and dependency edges wait for the next
attempt. The server restricts every page cursor, returned ID, and acknowledgement
to the frozen manifest. The worker independently rejects malformed, duplicate,
oversized, or incomplete paging. Repository, issue, and message text remains
explicitly untrusted context; control-plane constraints take precedence.

Manifest version 2 also stores a canonical, domain-separated SHA-256 integrity
binding over the ordered projection and each message's hidden recipient. The
server rechecks that binding and performs a whole-projection secret scan before
every page or manual package, so same-length source-row edits cannot change a
frozen handoff. A deterministic context failure while rendering a newly claimed
assignment terminally fails the fenced run and clears its lease instead of
leaving undisclosed work running until lease expiry. The worker verifies exact
assembled JSON bytes when the context is number-free; JSON numbers lose their
original wire spelling after parsing, so numeric contexts instead retain the
server-authoritative digest plus worker-side
schema, duplicate, count, and 64 KiB enforcement.

Claim responses have a separate 1.5 MiB ceiling, shared by coordinator and
native worker. This safely contains the worst-case JSON expansion of the bounded
200,000-byte prompt, the 64 KiB coordination projection, and the remaining
bounded envelope. Other successful worker JSON responses remain capped at
256 KiB. The coordinator measures the exact encoded outer claim before sending
it and deterministically fails an oversized assignment without logging its lease
or bearer tokens.

The fenced worker protocol supports publishing bounded status or next-agent
messages and acknowledging only IDs in the current run's frozen manifest. A
mixed valid/foreign acknowledgement fails atomically. The
native first-release worker retrieves and acknowledges context but does not yet
publish arbitrary mid-turn status or question events. A successful automated
run writes a server-generated terminal next-agent handoff, and a manual
reservation applies the same frozen/bounded semantics through its structured handoff
package. This allows another machine to continue from commits, test results,
decisions, and blockers without sharing a Codex chat transcript.

Truncation never mutates, marks read, or deletes omitted durable messages. The
worker prompt, manual package, and dashboard display the same trusted omission
warning and counts. An operator can consolidate old history into a new bounded
handoff when every historical detail is required.

The first release injects this context only before a Codex turn. It does not
interrupt or inject new messages into an already-running SDK turn. An operator
message posted mid-run is therefore durable for the next run/turn, while lease
loss or urgent intervention still requires draining or revoking the worker.

## 11. GitHub integration

A dedicated GitHub App is approved for this system. Its private key remains in
the control-plane secret store. Workers receive only short-lived installation
tokens scoped to the selected repository; they never receive the App private
key.

Initial permissions should be limited to what is required, normally:

- Repository metadata: read.
- Contents: read/write for assigned feature branches.
- Pull requests: read/write.
- Checks and commit statuses: read.

Administrative repository access, branch-protection changes, workflow-secret
changes, and automatic merging are excluded.

The initial polling-based control plane will:

1. Resolve and reconcile repository state through fixed, bounded GitHub API
   operations. Any future webhook ingress must be verified and deduplicated
   before it can replace or supplement polling.
2. Allocate the branch before execution.
3. Refuse default-branch pushes at both policy and branch-protection layers.
4. Allow the worker to commit and push the allocated branch.
5. Create or update one idempotent **draft** pull request for the job.
6. Track checks and reviews without interpreting them as merge approval.
7. Leave the pull request unmerged. The first release intentionally has no
   merge executor. A future action-specific executor may merge only after an
   authenticated, expiring approval bound to the current head commit and exact
   effect.

Draft-PR publication is bound to the worker's immutable completed commit SHA.
Immediately before every pull-request POST or PATCH, the coordinator reads the
assigned remote branch and requires that exact SHA. Before a PATCH it also
fetches the selected pull request and verifies its number, URL, repository ID
and name, head branch and SHA, base branch, open state, and draft state. The
mutation response is checked against the same identity again before PostgreSQL
records success.

GitHub does not provide an atomic "mutate this pull request only if this branch
still has SHA X" operation. A ref can therefore move in the narrow interval
between the final read and the mutation. The post-response check detects that
condition, but it cannot undo a title/body mutation already accepted by GitHub.
For the pilot, each assigned branch has one fenced worker, uses only exact
non-force publication, and is treated as ambiguous work if the post-check does
not match. This residual provider race must be reassessed before allowing
multiple writers or less-trusted workers on one publication branch.

## 12. Linear integration

Linear remains the planning source of truth. The control plane normalizes its
issues into `work_item` records and maps configured states into schedulable,
active, blocked, review, and terminal categories.

- Project/team, label, assignee, and state gates are explicit configuration.
- Bounded polling is the first-pilot inbound and repair mechanism. Verified,
  deduplicated webhooks may be added later without changing PostgreSQL
  authority.
- Linear credentials live only in the control plane.
- Workers and Codex do not receive unrestricted raw GraphQL access.
- Secret-looking Linear title, description, state, label, blocker, or snapshot
  content is rejected before persistence. Linear issues are not a secret store.
- Bounded status updates and progress/workpad comments may be automated.
- Every mutation is driven by a durable PostgreSQL outbox event. Linear
  comments include that event's stable hidden marker so an at-least-once retry
  is recognizable; the provider API does not make an ambiguous success
  exactly-once.
- A Linear outage stops new planning decisions but need not discard safe local
  work. Completion remains pending until external state reconciles.

The exact RoutePlanner Linear workflow mapping remains a configuration decision
and must be tested against a scratch issue before production use.

### 12.1 Implemented polling configuration

The control-plane runtime runs one bounded repair poller. It uses the fixed
`SymphonyControlPlaneIssues` GraphQL document, accepts at most 20 pages of 100
issues per configured project, and reduces provider failures to non-sensitive
error codes. The Linear API key remains only in the coordinator environment.

Polling is opt-in per PostgreSQL project. `projects.settings` uses this shape:

```json
{
  "linear_project_slug": "route-planner",
  "linear_sync": {
    "enabled": true,
    "project_slug": "route-planner",
    "allowed_states": ["Todo", "In Progress"],
    "allowed_labels": ["codex"],
    "terminal_states": ["Done", "Canceled"],
    "default_repository": "owner/route-planner",
    "repository_routes": {
      "ios": "owner/route-planner-ios",
      "android": "owner/route-planner-android"
    },
    "required_capabilities": ["route-planner"],
    "capabilities_by_label": {
      "ios": ["macos", "xcode"],
      "android": ["android-sdk"]
    },
    "network_access": false,
    "model": null,
    "reasoning_effort": null
  }
}
```

An empty state list permits any non-terminal state; a non-empty list is a
case-insensitive allowlist. An empty label list applies no label gate; otherwise
an issue must have at least one allowed label. Route labels may select several
repositories, producing one safe `agent` job per repository. If no route label
matches, `default_repository` is used. A project with exactly one registered
repository may omit the route fields.

The poller stores every bounded issue snapshot, including blocker identifiers
and the blockers' Linear project metadata. It creates only `agent` jobs and
never derives merge, deploy, destructive, or secret-change jobs from Linear
state, labels, descriptions, or relations. Before enqueueing an agent job, it
uses the bounded GitHub App client to resolve the repository's current default
branch to a 40- or 64-character commit SHA. The resolver binds both the
`owner/repository` name and the immutable positive GitHub repository ID stored
at provisioning. If repository routing is ambiguous, the route is unknown,
GitHub is unavailable, or no valid SHA is returned, the work item remains
visible with a routing deferral and no executable job.

Global repair bounds are configured through
`LINEAR_SYNC_POLL_INTERVAL_SECONDS`, `LINEAR_SYNC_INITIAL_DELAY_SECONDS`,
`LINEAR_SYNC_PAGE_SIZE`, and `LINEAR_SYNC_MAX_PAGES`. The project provisioning
task leaves polling disabled unless `--linear-sync` is specified and requires at
least one explicit `--linear-state` dispatch gate when enabling it from the
command line. Provisioning also requires `--github-repository-id`; repository
names alone are not accepted as the durable GitHub identity.

Later repositories are added to an existing project through the explicit
`symphony.repository.provision` operator task. It derives the canonical
credential-free GitHub HTTPS clone URL from a bounded `owner/repository`,
requires the positive immutable GitHub repository ID and an operator actor,
and records repository configuration plus audit evidence atomically in
PostgreSQL. This local operation does not change the GitHub App installation or
a worker repository allowlist.

Cross-project and cross-repository ordering is added through
`symphony.job.add_dependency`. Its `--job-id` is the downstream job and its
`--depends-on-job-id` is the prerequisite. An explicit confirmation and
trusted operator actor are required. A transaction-scoped PostgreSQL advisory
lock serializes graph mutations; after taking it, the dependency guard locks
both endpoint jobs and rejects cycles before the edge and its audit record
commit. Provider-controlled issue text cannot invoke either task.

## 13. Slack notifications

The first Slack integration is outbound only. Send notifications for:

- Approval requested.
- Job blocked.
- Job or worker failed.
- Draft pull request ready with check status.

Each message links to the authenticated dashboard and relevant Linear/GitHub
object. Slack delivery uses the transactional outbox and bounded retries. A
failure is visible but never fails or advances the engineering job.

Do not accept slash commands, buttons, reactions, or free-form Slack messages as
control-plane instructions in the first release.

## 14. Approval and autonomy policy

The following actions are allowed without a human approval once a Linear item is
eligible and project policy permits it:

- Claiming and leasing a job.
- Creating an assigned clone/worktree and feature branch.
- Editing and testing inside the disposable leased workspace.
- Committing and pushing the assigned non-default branch.
- Creating or updating a draft pull request.
- Reading checks and reviews.
- Updating configured Linear progress/status fields and comments.
- Sending outbound Slack notifications.

Once an action-specific executor exists, the following always require explicit
approval in the authenticated dashboard before that executor may perform them:

- Merging a pull request.
- Deploying to any environment.
- Destructive operations outside the disposable leased workspace.
- Adding, changing, rotating, or deleting secrets.

Approvals are one-time, narrowly scoped, expiring capabilities—not blanket
permission for an agent or project. The approval screen must show the exact
repository, commit/digest, target, action, and expected effect. Execution must be
idempotent and its result appended to the audit log.

The first bootstrap and owner-run maintenance cannot depend on a dashboard that
is stopped or not yet deployed. Those runbook operations still require explicit,
separately recorded owner authorization for the exact command and target; they
do not create a reusable coordinator approval and cannot be initiated by a job.

The first release includes the generic approval, expiry, executor pinning, and
single-use consumption primitives for testing the security boundary. It does
not expose or execute merge, deployment, destructive, or secret-update jobs.
Recording a generic approval cannot make an absent protected executor
available. Those operations remain manual owner actions until each typed
executor, effect preview, reconciliation path, and acceptance test is added
deliberately.

## 15. Deployment and portability

### 15.1 Phase one: Windows Docker Desktop

The initial control plane runs in Docker Desktop on the current Windows
development PC. At minimum, Compose should define independently health-checked
services for:

- Control-plane API, scheduler, dashboard, and adapters.
- Dedicated PostgreSQL.
- A same-host TLS reverse proxy is mandatory for any LAN/VPN access. The raw
  application port remains published only on loopback.

Requirements:

- PostgreSQL data is stored on a dedicated persistent volume.
- Database identities are split three ways: an initialization-only superuser,
  a non-superuser database/schema-owning migration and recovery role, and a
  runtime role limited to connect, schema usage, table DML, and sequence/type
  use. The coordinator receives only the runtime URL.
- PostgreSQL runs as its pinned image user with all Linux capabilities dropped,
  a read-only root filesystem, and only its data volume and bounded runtime
  `tmpfs` paths writable.
- Container restart policies recover ordinary host/application restarts. A
  clean coordinator restart is immediate. After an unclean PostgreSQL or
  Docker-daemon loss, a replacement runtime fails closed until 660 seconds
  after the last durable runtime heartbeat, then increments the singleton
  runtime generation and resumes. This quiescence window fences a still-running
  privileged provider operation from its replacement.
- Database migrations are explicit, versioned, backed up before upgrade, and
  executed by a one-shot data-network-only migrator while the coordinator is
  confirmed stopped. Recovery uses a separate profile-gated maintenance service
  with the same restricted database role and no provider/operator/session
  credentials. The coordinator entrypoint never migrates.
- The dashboard and worker endpoint are reachable remotely only through the
  same-host TLS reverse proxy on approved LAN/VPN interfaces and still require
  application authentication. The raw coordinator HTTP port is hard-coded to
  loopback and is never LAN/VPN-published.
- PostgreSQL advisory locks are database-primary-local. Before any restored or
  cloned replacement is exposed, the old PostgreSQL endpoint and old
  coordinator must be network-fenced and proven unreachable from every
  coordinator/worker LAN and VPN path; otherwise both primaries may coordinate
  work independently and create split-brain.
- Docker socket access is not mounted into the control plane or an agent job.
- PostgreSQL has no published host port. Only PostgreSQL, the coordinator, and
  the data-only migrator/maintenance/backup clients join the internal data
  network; only the coordinator also joins the edge network. The coordinator
  drops all Linux capabilities, runs with a read-only root filesystem, and
  receives no Docker or Codex host state.
- Native workers remain separate from the control-plane containers when they
  need host Codex authentication or host-specific developer tools.
- A Windows reboot is treated as a normal recoverable outage and tested before
  the RoutePlanner pilot advances.

### 15.2 Shared Windows worker profile

The Threadripper ham-radio workstation is a strong optional Windows worker, not
the sole durable authority. Its two 2 TB NVMe devices are configured as RAID 1,
which improves local availability but is not a backup. The RAID implementation
is not yet identified; before relying on the mirror operationally, determine
whether it is AMD firmware RAID, Windows Storage Spaces, or another implementation
and establish health/failed-drive alerting for both physical devices.

Radio and contest activity has priority. The worker must support manual drain
and, later, a schedule or station-aware drain policy. VM/container networking
must not alter the radio-facing network path without a deliberate station test.

### 15.3 Phase two: Proxmox VE

The target control-plane host is a Linux VM on the i7-6950X Proxmox VE system.
The application remains containerized inside the VM. Do not couple its data
model or worker protocol to Docker Desktop.

The migration plan is:

1. Drain workers, stop the coordinator, and prove it no longer holds the
   PostgreSQL runtime advisory lock.
2. Verify a fresh PostgreSQL backup and restore test.
3. Capture the final database state, then set the target deployment's
   `SYMPHONY_EXPECTED_FENCING_EPOCH` to the current epoch plus one before the
   restored coordinator can start.
4. Restore or migrate PostgreSQL into the Linux VM while the coordinator
   remains stopped.
5. Move secret references and certificates through the approved secret process.
6. Preserve the control-plane DNS name, or update workers through signed
   configuration.
7. Run the offline `symphony.recovery.enter` and
   `symphony.recovery.bump_epoch` commands. The bump must make PostgreSQL match
   the configured target epoch; normal startup remains refused.
8. Inspect the credential-free recovery status and reconcile GitHub, Linear,
   ambiguous outbox deliveries, and active work before explicitly running
   `symphony.recovery.resume`.
9. Start the coordinator, rotate every stale worker bearer through the approved
   secret-update process, register the worker, and run the RoutePlanner smoke
   path.

Proxmox snapshots can assist rollback but do not replace an application-consistent
PostgreSQL backup.

## 16. Backup and recovery

### 16.1 Required policy decision

An off-host backup destination and retention schedule must be approved before
the system is considered production-ready. RAID 1, Docker volumes, VM snapshots,
and GitHub are not substitutes for a control-plane backup.

Until that choice is made, the proposed minimum is:

- Encrypted nightly logical PostgreSQL backup retained for 14 days.
- Encrypted weekly backup retained for eight weeks.
- At least one copy outside the active host and its mirrored storage.
- Automated backup-success and backup-age checks.
- Monthly restore into an isolated PostgreSQL instance.
- Initial recovery targets of 24-hour RPO and four-hour RTO.

These values are proposals, not confirmed commitments. Point-in-time recovery
with archived WAL should be added if a 24-hour RPO proves insufficient.

Also back up versioned deployment configuration, database migrations,
certificate recovery material, and secret-store recovery instructions. Store
actual secrets in the chosen secret/password system, not in repository files or
ordinary database dumps.

A backup is verified only after `pg_dump` exits successfully,
`pg_restore --list` accepts it without network access, and it restores into a
disposable nonroot, read-only, capability-free, resource/log-bounded PostgreSQL
instance with no network. Exact temporary object names must be absent before
creation; label them with the backup ID and reverify name/ID/label before any
cleanup so a collision is never deleted. Write each attempt beneath a unique,
protected staging directory on a sufficiently sized filesystem. Promote the
whole directory by a non-overwriting same-volume rename only after schema,
migration-history, and singleton-system-state checks pass; a failed attempt must
leave the last verified backup untouched.

Worker workspaces are disposable and are not backed up. Work becomes durable
when committed and pushed, or when captured in an explicit handoff artifact.

### 16.2 Recovery sequence

1. Drain workers if the old coordinator is reachable, then stop the coordinator
   completely. Recovery mutations use a PostgreSQL advisory lock and refuse to
   run while the coordinator holds it.
2. Before attaching the restored database, set the deployment's non-secret
   `SYMPHONY_EXPECTED_FENCING_EPOCH` to restored epoch `N + 1`. A restored
   snapshot at epoch `N` therefore cannot start normally.
3. Restore PostgreSQL and application configuration to a clean host. Do not
   start the control plane.
4. Run offline recovery status, enter recovery with expected database epoch
   `N`, then bump the epoch. Enter records `N`; resume is transactionally
   impossible until the singleton row reaches a later epoch.
5. Confirm status reports epoch `N + 1`, maintenance enabled, provider writes
   disabled, and recovery required. Pre-bump worker bearers, job leases, and
   outbox claims now fail their database epoch checks.
6. With the coordinator still offline, reconcile open jobs against Linear
   issues, GitHub branches, pull requests, checks, merge state, and every
   ambiguous processing outbox delivery. Rebuild only mutations proved missing;
   never replay an unknown destructive or provider action.
7. Review pending approvals and invalidate any whose input digest no longer
   matches. Quarantine orphaned worker workspaces.
8. Run the explicit offline resume command only after provider state has been
   reconciled. This atomically clears recovery/maintenance and enables provider
   writes; the transition is audit-recorded.
9. Start the control plane. Rotate each stale worker bearer with owner approval,
   install it only on that machine, register the worker, reconcile its prior
   workspace, and then remove its drain.

The restored database cannot determine by itself that an operator attached an
old snapshot. The required operational interlock is to advance the configured
expected epoch before any restored coordinator start; startup equality checking
then makes an undeclared rollback fail closed.

## 17. Security requirements

Before unattended RoutePlanner work, the implementation must provide:

- Authenticated dashboard requests plus authorization and CSRF checks on every
  mutation.
- TLS for dashboard and worker traffic, including across LAN/VPN, and for any
  future webhook endpoint.
- Per-worker revocation and credential rotation.
- Authenticity validation for any enabled GitHub or Linear webhook; protect the
  outbound Slack credential as a write-only secret.
- Least-privilege GitHub App and Linear identities.
- Short-lived repository credentials; no personal GitHub token in prompts.
- Machine-local Codex credentials excluded from logs, handoffs, and backups.
- Secrets referenced by name and injected only into the component that needs
  them.
- Log redaction and tests for tokens, authorization headers, environment
  variables, and tool output.
- A bounded fail-closed scan of staged added content before commit/push,
  including a per-start non-secret canary and high-confidence credential
  patterns. This is defense in depth, not permission to place secrets in a
  workspace.
- Canonical workspace containment and safe cleanup that cannot traverse outside
  the leased root.
- A dedicated worker OS account that is non-administrative, is not a member of
  `docker-users`, and is shared with no unrelated process or interactive
  session. Native startup and every run preflight inspect raw token-group SIDs,
  rejecting even disabled/deny-only Administrators membership and any resolved
  local `docker-users` membership before registration.
- Sandboxed job execution and explicit project network policy.
- A deterministic per-start OS isolation probe. It must fail closed unless
  protected-path reads and parent-process inspection are denied; Windows must
  use the elevated different-SID backend. No provider credential may be issued
  until every Codex sandbox descendant is verified absent.
- Default-branch protection, required pull requests, and required checks.
- Required pull-request checks execute untrusted code only on GitHub-hosted or
  equivalently disposable isolated runners with read-only tokens, no privileged
  secrets, and no privileged LAN/VPN route. Audit `pull_request_target` and
  reusable workflows before enabling unattended work.
- Dependency/version inventory and a worker preflight compatibility gate.
- Database access restricted to the control plane, migration job, and approved
  backup path.

The iOS worker keeps Apple signing material in the Mac's approved local keychain
or signing system. It is not copied into PostgreSQL or general worker payloads.

## 18. Failure behavior

| Failure | Required behavior |
| --- | --- |
| Control-plane process restart | Recover all jobs, leases, retries, approvals, and outbox entries from PostgreSQL; reconcile connected workers |
| PostgreSQL unavailable | Stop new dispatch and approvals; workers may preserve local work but must stop external side effects when lease safety cannot be established |
| Linear unavailable | Stop new eligibility decisions; retain work and retry idempotent status mutations later |
| GitHub unavailable | Preserve commits locally, mark publishing pending, and do not report completion or create another attempt blindly |
| Slack unavailable | Retry through outbox and alert elsewhere/dashboard; never change job outcome |
| Worker/VPN interruption | Mark suspect and let lease rules move any expired running job to reconciliation; never requeue that original, and create separately identified replacement work only after owner review |
| Mac sleeps | Queue Mac-only jobs; do not weaken Xcode/iOS capability requirements |
| Check failure | Keep draft PR and job visible; return to the same worker when safe or request a new attempt according to policy |
| Approval expires or input changes | Require a new dashboard approval |
| Unknown result of destructive action | Fail closed and require operator reconciliation |

## 19. Observability and routine operations

Every log, metric, and trace should carry project, job, attempt, worker, lease,
and provider identifiers where applicable. At minimum expose:

- Queued/running/blocked jobs and queue age by capability.
- Worker health, capacity, drain state, tool versions, and heartbeat age.
- Lease renewals, expirations, stale-token rejections, and reconciliation age.
- Provider polling or webhook lag, API errors, rate limits, and outbox backlog.
- Codex turn duration, outcome, and token/cost accounting when available.
- Pull-request/check state and approval age.
- Recent bounded operator-targeted messages and their unacknowledged count.
- PostgreSQL health, migration version, backup age, and last restore-test date.

Slack alerts should be actionable and link to the dashboard. Routine runbooks
must cover worker enrollment/revocation, drain, orphan workspace cleanup,
provider credential rotation, database migration/rollback, backup restore,
Windows-to-Proxmox migration, and coordinator upgrade.

## 20. RoutePlanner staged acceptance

The pilot proceeds in stages. Failure at a stage blocks the next one.

### Stage 0: Control-plane foundation

- Start the Windows Docker Desktop stack with dedicated PostgreSQL.
- Configure dashboard authentication, worker TLS, GitHub App, Linear scratch
  scope, and Slack notifications.
- Exercise a synthetic job without Codex and prove lease, outbox, audit, restart,
  and stale-fencing behavior.

**Acceptance:** Restarting any application container does not duplicate a job,
attempt, branch, or draft pull request, and only the dashboard can approve a
coordinator-managed gated test action. Advisory Linear comments and Slack
webhooks are explicitly at-least-once: an ambiguous provider success may be
repeated with the same stable marker or delivery ID and must never change job
state.

### Stage 1: RoutePlanner service repository

- Enroll one positively attested Windows worker. Linux remains manual-handoff-only
  in v1.
- Dispatch one deliberately small Linear issue.
- Create an isolated workspace and assigned feature branch.
- Run Codex through the SDK, execute tests, commit, push, create one draft PR,
  update Linear, and notify Slack.

**Acceptance:** No default-branch write is attempted; one issue produces one
active lease, one branch, and one draft PR; logs contain no Codex, GitHub, or
Linear credential.

### Stage 2: Recovery and idempotency

- Restart the coordinator during execution.
- Disconnect the worker before and after a branch push.
- Redeliver GitHub and Linear events.
- Simulate GitHub, Linear, Slack, and PostgreSQL interruptions.

**Acceptance:** Safe work resumes or reconciles without duplicate branches,
pull requests, or concurrent attempts. Repeated advisory comments or Slack
notifications carry the same event identity and are recognizable as retries.
Ambiguous destructive outcomes stop for review.

### Stage 3: Manual Codex App handoff

- Reserve a RoutePlanner issue for interactive work.
- Produce a commit/PR and structured handoff from Codex App work.
- Reconcile it into the same job/audit model.

**Acceptance:** Manual and automated work cannot claim the same job
simultaneously, and the next worker receives exact commit, tests, decisions, and
blockers without needing the previous chat transcript.

### Stage 4: macOS and iOS

This stage begins only after the iOS repository or monorepo location is chosen.
Begin with an authenticated dashboard reservation and manual Codex App handoff
over LAN/IPSec VPN. Enroll an unattended Mac worker only after its deterministic
Seatbelt preflight positively attests protected-path and parent-process
isolation and complete descendant termination; advertise exact Xcode/iOS
capabilities and dispatch a small task against a versioned service contract or
mock.

**Acceptance:** The job waits while the Mac is unavailable, runs only on a
compatible Mac, and produces a draft PR plus durable handoff to the service-side
work. Automated execution additionally survives laptop sleep through
lease/reconciliation rules and passes the isolation gate; otherwise execution
remains a manual reservation.

### Stage 5: Android and cross-project dependencies

After its repository layout is chosen, add Android capabilities and test a
Linear parent issue whose service, iOS, and Android child jobs have explicit
contract dependencies.

**Acceptance:** Repository layout does not alter scheduler correctness;
dependency release is based on durable commits/contracts and configured review
gates rather than informal chat state.

## 21. Explicit non-goals for the first production release

- Multiple active control-plane schedulers or automatic controller failover.
- Any coordinator-performed pull-request merge or deployment.
- Approval through Slack, Linear comments, or GitHub comments.
- Central storage or transfer of Codex account credentials.
- Remote control or scraping of the Codex desktop user interface.
- Cross-host migration of a live Codex thread.
- Public Internet exposure of the dashboard or worker API.
- Arbitrary multi-user or untrusted-tenant execution.
- Kubernetes deployment.
- Deciding RoutePlanner's future iOS/Android monorepo-versus-polyrepo layout.

## 22. Decisions still required

The following are intentionally open and must be resolved at the appropriate
implementation milestone:

1. The implementation uses the retained Elixir/Phoenix runtime for the
   coordinator and a native TypeScript worker using the official Codex SDK;
   long-term packaging can be revisited after the pilot.
2. The pilot uses per-request HTTP Basic authentication plus CSRF. The HTTPS
   certificate/DNS arrangement remains open, and a time-bounded step-up flow is
   required before any protected-action executor can be introduced.
3. PostgreSQL backup destination, retention, RPO, and RTO.
4. Exact Linear state/label/assignee mapping for RoutePlanner.
5. iOS and Android repository layout.
6. macOS signing and simulator/device automation policy.
7. Windows worker sandbox and network policy per project, plus the future
   containment design required before unattended macOS or Linux execution.
8. Whether the Threadripper RAID 1 is AMD firmware RAID, Storage Spaces, or
   another implementation, plus its monitoring method.
9. Final heartbeat, lease, and reconnect timing after LAN/VPN/laptop testing.

None of these open choices changes the core decision: PostgreSQL is the durable
coordination authority, workers execute through the Codex SDK using machine-local
Codex authentication, and GitHub draft-pull-request creation is reconciled to a
single repository/head/base identity. Linear comments and Slack notifications
are advisory at-least-once deliveries with stable event identities. Sensitive
actions require an authenticated dashboard approval once a purpose-built
executor exists; they remain unavailable in the first release.
