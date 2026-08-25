# RoutePlanner pilot acceptance checklist

This checklist turns the architecture into a staged go/no-go pilot. Do not
advance a stage while any required observation is missing.

## Inputs required from the owner

- [ ] Exact RoutePlanner GitHub `owner/repository` and numeric repository ID
- [ ] Default branch name
- [ ] GitHub App ID and installation ID
- [ ] Approved GitHub App private-key storage method
- [ ] Default-branch ruleset/protection that requires pull requests and blocks
      force pushes and branch deletion
- [ ] At least one required GitHub check. It runs on a GitHub-hosted or
      equivalently disposable isolated runner with a read-only token, no
      repository/organization/deployment/signing secrets, and no privileged
      LAN/VPN route; `pull_request_target` and reusable workflows have been
      audited. A local-only scratch result is not sufficient for unattended
      publication.
- [ ] Linear project slug, eligible state or states, dispatch label, and worker
      capability label
- [ ] Slack destination and webhook storage method
- [ ] Approval to create the PostgreSQL, operator, session, integration, and
      worker secrets
- [ ] HTTPS DNS name/certificate choice before any non-loopback worker connects
- [ ] Off-host PostgreSQL backup destination and retention decision before
      unattended production use

The future iOS and Android repository layout is not required for the service
pilot and remains deliberately undecided.

## Stage 0: isolated coordinator foundation

- [ ] Compose configuration renders without warnings.
- [ ] `SYMPHONY_OUTBOUND_PROVIDERS_ENABLED=false` is visible in rendered
      coordinator configuration; the dashboard shows **Outbound providers
      blocked**, and injected-transport tests prove GitHub, Linear, and Slack
      clients return `outbound_providers_disabled` without calling transport.
- [ ] Coordinator and dedicated PostgreSQL services become healthy.
- [ ] Bootstrap admin, schema-owning migrator/recovery, and runtime application
      PostgreSQL roles are distinct; the coordinator cannot create a table,
      database, role, run a migration, or read or mutate
      `public.schema_migrations`.
- [ ] One-shot migrator and profile-gated maintenance services join only the
      internal data network and receive no GitHub, Linear, Slack, operator, or
      session secret.
- [ ] The coordinator remains stopped through migration and starts only after a
      successful migrator dependency; its entrypoint never auto-migrates.
- [ ] PostgreSQL has no host-published port.
- [ ] The raw coordinator HTTP port is always published only on loopback; any
      LAN/VPN access uses a same-host TLS reverse proxy that alone publishes 443.
- [ ] Dashboard rejects unauthenticated access.
- [ ] Worker API rejects missing and incorrect bearer credentials.
- [ ] Synthetic job survives a coordinator restart with one durable state.
- [ ] An unclean PostgreSQL restart refuses replacement runtime authority for
      the documented 660-second quiescence window, then returns healthy with
      exactly one generation advance and no duplicate durable identities.
- [ ] Concurrent workers cannot claim the same job.
- [ ] A stale lease token and stale fencing token are rejected.
- [ ] Generic approval primitives reject expiry, digest, worker, or one-time-use
      mismatches, while a protected synthetic merge kind remains unexecutable
      even if an approval record exists.
- [ ] Slack failure leaves job state unchanged and remains visible as an outbox
      failure.
- [ ] Fresh logical backup passes `pg_restore --list`, restores into a
      network-none isolated PostgreSQL instance, and is atomically promoted from
      unique protected staging without overwriting the prior verified backup.
- [ ] The restore drill refuses exact container/volume name collisions, labels
      newly created objects with the backup ID, verifies labels again before
      cleanup, and runs PostgreSQL nonroot with a read-only/capability-free,
      resource- and log-bounded container.
- [ ] Before exposing any restored or cloned replacement, the old PostgreSQL
      endpoint and old coordinator are network-fenced and proven unreachable
      from every coordinator/worker LAN and VPN path. Database-primary-local
      advisory locks alone cannot prevent cross-primary split-brain.
- [ ] Fresh migration creates one recovery-gated `system_state` row; normal
      startup is refused until the explicit first-activation resume.
- [ ] Offline recovery enter plus epoch bump rejects the prior worker bearer,
      active job lease, and outbox claim.
- [ ] Linear polling, GitHub pull-request polling, and outbox provider dispatch
      make zero provider calls while recovery/maintenance is set, and remain
      gated until explicit provider-state reconciliation and resume.
- [ ] Killing the PostgreSQL runtime-lock holder restarts every later HTTP,
      scheduler, and provider child under `rest_for_one` supervision.

**Go condition:** one PostgreSQL authority, one claim, no duplicate attempt,
branch, or draft pull request, the authenticated dashboard is the only approval
surface for coordinator-managed in-service actions, and the first release
exposes no protected-action executor. Bootstrap and manual maintenance retain
their separately recorded owner-authorization boundary. Advisory Linear/Slack
delivery is at-least-once and a retry retains its event identity.

## Stage 1: small service-side issue

- [ ] A scratch Linear issue matches an explicit state and label gate.
- [ ] Polling records the issue and current trusted GitHub base SHA.
- [ ] Exactly one `agent` job is created for the RoutePlanner repository.
- [ ] One approved Windows native worker registers with a dedicated Codex profile and
      an exact repository allowlist.
- [ ] The worker runs under a dedicated local standard-user OS account that is
      not a member of `Administrators`, `docker-users`, or another host-
      administration group; no unrelated process or interactive session shares
      the account, and it exclusively owns the workspace/state/Codex roots.
- [ ] The first `git.exe` on the trusted absolute `PATH` is exactly
      `C:\Program Files\Git\cmd\git.exe`.
- [ ] Before registration, the native worker's deterministic sandbox preflight
      proves that model-run commands cannot read non-secret canaries in the
      worker state root or dedicated Codex home and cannot inspect the parent
      worker process memory. It also proves a different sandbox SID, the elevated
      backend, denial of a deliberately readable outside-workspace canary, and
      denial of a trusted loopback network connection with zero accepted
      connections. Read, write, truncate, delete, and create operations are each
      denied for protected/outside paths and the trusted parent verifies exact
      canary identity and contents remain unchanged. Project-local Codex config
      and fake Git executables are ignored; a model-created detached descendant
      is absent after Job Object shutdown. An unelevated or inconclusive result
      fails closed.
- [ ] The exact sandbox separately proves read, write, and duplex denial for
      every detected Docker Desktop, credential-agent, SSH/GPG, Codex, and
      password-manager named pipe plus its parent-created pipe canary. This proof
      reruns before every turn; any pipe inventory change requires a worker
      restart and fresh attestation.
- [ ] The unattended worker advertises no `docker` capability, uses exactly one
      concurrent run, and applies approved Job Object ceilings for active
      processes, aggregate memory, hard CPU rate, and wall-clock duration.
- [ ] A newly provisioned worker cannot heartbeat/claim past pending
      registration and remains drained until the owner explicitly resumes it.
- [ ] Worker uses an isolated workspace beneath its configured root.
- [ ] After Codex has controlled the workspace, before every subsequent trusted
      Git invocation (including staging and publication), the worker's no-follow
      scan proves the complete workspace—including `.git` objects, refs, logs,
      and other metadata—contains no reparse point or junction into worker state,
      the Codex profile, or any other host path, and no regular file has an NTFS
      link count greater than one.
- [ ] The exact sandbox cannot create a workspace hard link to protected state,
      Codex-home, or deliberately readable same-volume outside canaries; every
      destination remains absent and the trusted parent verifies the source
      identity and contents are unchanged.
- [ ] Fetch token is requested on demand and is absent from URL, argv, Git
      config, disk, logs, Codex environment, and API events.
- [ ] Initial fetch, refresh, push, and remote-head verification use only the
      ephemeral transport metadata outside the workspace; a concurrent change
      to workspace remotes, local Git configuration, proxy settings, URL
      rewrites, or credential helpers cannot receive the token.
- [ ] Assigned branch begins with `codex/`; no default-branch write is attempted.
- [ ] Codex edits and tests only inside the leased workspace.
- [ ] The Codex turn is terminated and the worker positively verifies that no
      sandbox descendant remains before requesting any push credential.
- [ ] The bounded staged-added-content scan rejects its per-start canary and
      high-confidence test credentials without reporting their values.
- [ ] A pre-authenticated request from an older worker credential generation is
      rejected after rotation at registration, heartbeat, claim, message,
      repository-credential issuance, publication-report, and completion
      boundaries.
- [ ] The credential-incident drill also accounts for any GitHub installation
      token issued before worker rotation: stop the host and provider mutations,
      revoke the GitHub App installation if immediate invalidation is required,
      and do not resume until previously issued tokens have expired or GitHub has
      invalidated them.
- [ ] The resulting commit is a linear descendant of the trusted base SHA.
- [ ] Push uses the exact immutable
      `<scanned commit SHA>:refs/heads/<assigned branch>` refspec without force,
      and the worker verifies that the remote head is that exact SHA.
- [ ] Before every draft-PR POST/PATCH, the coordinator re-reads the assigned
      branch and requires that completed SHA; before PATCH it full-reads and
      verifies the selected PR identity, and after either mutation it verifies
      the response against the same repository, branches, and SHA.
- [ ] Simulate a branch move during draft-PR publication. Confirm the
      post-response mismatch fails closed for owner reconciliation, and record
      the residual GitHub ref race as an explicit pilot limitation rather than
      claiming atomic conditional PR mutation.
- [ ] Exactly one draft pull request exists.
- [ ] A synthetic over-limit message history still permits a claim: the newest
      bounded window is frozen and presented oldest-first, trusted metadata
      reports omissions, post-claim messages wait for the next attempt, and a
      mixed manifest/foreign acknowledgement changes no rows.
- [ ] Linear receives the bounded progress link with its stable hidden event
      marker.
- [ ] Slack receives the draft-PR notification with its stable delivery ID.
- [ ] The coordinator leaves the pull request draft and exposes no merge
      executor in the first release.

**Go condition:** the issue produces one fenced run, one branch, one verified
commit, and one draft PR with no credential canary in persisted state or logs.

## Stage 2: restart and ambiguity exercises

- [ ] Restart coordinator before the worker starts Codex.
- [ ] Restart coordinator while Codex is running.
- [ ] Disconnect the worker before a push.
- [ ] Disconnect the worker after GitHub accepts a push but before completion is
      reported.
- [ ] Simulate provider success immediately before PostgreSQL completion;
      confirm GitHub still has one draft PR and any repeated Linear/Slack
      advisory delivery retains the same marker or delivery ID.
- [ ] Sleep or suspend the worker long enough to expire its lease.
- [ ] Simulate temporary GitHub, Linear, and Slack failures.
- [ ] Re-run the Linear repair poll with unchanged source data.
- [ ] Confirm every expired running job enters `reconciliation_required`, even
      when no side effect is apparent, and that its original job can never be
      requeued.
- [ ] Inspect the exact workspace, branch, pull request, and provider identities;
      give the original job a terminal owner-reviewed disposition, then create
      separately identified replacement work only if more execution is needed.
- [ ] With more reconciliation rows than the list limit, resolve reviewed rows
      and repeat the offset-zero list. Confirm a nonzero offset is rejected and
      no row is skipped.
- [ ] Confirm there is no duplicate draft PR or concurrent attempt.

**Go condition:** every ambiguous side effect stops for reconciliation and every
original reconciliation job is terminally resolved without re-execution. Any
replacement has a separate identity, references the original job UUID, and
acquires its own newer fence only after owner review.

## Stage 3: manual Codex App handoff

- [ ] Reserve one queued RoutePlanner job in the dashboard.
- [ ] Automated workers cannot claim the reserved job.
- [ ] Dashboard presents exact repository, trusted base SHA, assigned branch,
      constraints, and the reservation's frozen bounded handoff messages. When
      history is omitted, both the dashboard and Codex package show the same
      trusted candidate/selected/omitted counts while every omitted row remains
      durable and unacknowledged.
- [ ] Interactive Codex App work produces a commit on the assigned branch.
- [ ] Operator submits commit SHA, pull-request reference, tests, decisions, and
      blockers as a structured handoff.
- [ ] Coordinator reconciles the branch and PR against GitHub before completing
      or releasing the reservation.
- [ ] The next automated or manual worker can proceed from durable artifacts
      without access to the prior chat transcript.

**Go condition:** manual and automated execution cannot own the same job at the
same time, and the handoff is complete enough for another machine.

## Stage 4: MacBook and iOS readiness

Begin only after the iOS repository or monorepo location is chosen.

The current v1 safety boundary permits interactive Codex App handoff on macOS.
Do not start the unattended native Mac worker until its deterministic Seatbelt
preflight proves parent-process and protected-path isolation and the worker can
verify complete descendant termination before credential issuance. If that
attestation is unavailable or inconclusive, keep iOS execution manual.

- [ ] A separate iOS repository, if chosen, is added to the existing
      `route-planner` project with `symphony.repository.provision`, its numeric
      GitHub repository ID, trusted operator actor, and explicit repository
      configuration confirmation.
- [ ] Mac trusts the coordinator HTTPS certificate on LAN and through pfSense
      IPSec VPN.
- [ ] If automated Mac execution is enabled, its outbound-only worker has its
      own credential, a Codex profile distinct from interactive Codex App state,
      exact Xcode/SDK/simulator/signing capabilities, and a passing mandatory
      isolation preflight. Otherwise, the dashboard reserves the job for manual
      Codex App handoff and none of those worker-enrollment checks apply.
- [ ] If automated Mac execution is enabled, an iOS-only job remains queued
      while the Mac is absent and laptop sleep causes lease loss/reconciliation,
      not concurrent work.
- [ ] Service contract or mock is referenced by a durable commit/artifact.
- [ ] Draft iOS PR and structured handoff are produced without exporting Apple
      signing material.
- [ ] A job that changes binary native assets stops at the v1 manual
      handoff/owner-review boundary; no binary scanner exemption is added.

## Stage 5: Android and cross-repository coordination

- [ ] Android repository location is registered after its layout decision.
- [ ] Android SDK/toolchain capabilities are verified on an approved worker.
- [ ] Service, iOS, and Android child jobs have explicit durable dependency
      edges added with the downstream `--job-id`, prerequisite
      `--depends-on-job-id`, trusted actor, and `--confirm-dependency`.
- [ ] A downstream job remains unclaimable until prerequisite commits/contracts
      satisfy the configured gates.
- [ ] Coordination messages and handoffs are visible across repository jobs.
- [ ] Parent Linear item reflects durable child state rather than chat-only
      claims.

## Pilot evidence to retain

The isolated foundation baseline is recorded in
[the 2026-08-25 validation report](validation-report-2026-08-25.md). It does not
replace evidence from the approved real RoutePlanner activation.

Retain identifiers and sanitized evidence, not credentials:

- work item, job, run, worker, and fencing-token identifiers;
- base and head commit SHAs;
- feature branch and draft pull-request URL;
- test names/results and check conclusions;
- audit and outbox event IDs;
- restart/disconnect timestamps and reconciliation outcome;
- backup identifier and isolated restore-test result.

Never copy Codex authentication, GitHub tokens, Linear keys, Slack webhook URLs,
worker bearer credentials, private keys, or raw secret-bearing command output
into this evidence package.
