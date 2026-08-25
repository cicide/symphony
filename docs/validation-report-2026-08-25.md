# Local control-plane validation report — 2026-08-25

This report records the isolated Docker Desktop foundation validation for the
local Symphony control plane. It is not evidence of production activation:
real GitHub, Linear, Slack, RoutePlanner worker, remote TLS, and Proxmox paths
were deliberately not enabled.

## Validated artifacts

- Branch: `codex/local-symphony-control-plane`.
- Full isolated failure-mode baseline image:
  `local/symphony:goal-20260825`, image ID
  `sha256:3948c765f4fe10631e32ca6176ae45979391348feb5345e65155ab36a70032e9`.
- Deployed Stage 0 image: `local/symphony:stage0-20260825`, image ID
  `sha256:4155602498bea1cf0912bf6c09ddc25dac6d1a098f39e1dc217be3cd168da4a3`.
- Final pre-commit source snapshot: 383 files, manifest SHA-256
  `e478bfa036f38d805ec805e81f13c432c3ee26d7012253a67d3708f63b7d4e06`.
- Pinned PostgreSQL image digest:
  `sha256:84560e3b9c6874893fc4e2854f5dc3e7c1a37bc9d1dfd7a8c641310ae22ba5ad`.
- Pinned Elixir toolchain image digest:
  `sha256:dff666bd232f8acd33fa7b9f5256ac7dba91c7dd9a493239c594051db18e34f6`.

## Source and dependency gates

- The repository's exact `make -C elixir all` gate passed in a pinned Linux
  toolchain container against a newly created PostgreSQL database.
- Elixir formatting, warnings-as-errors compilation, specification coverage,
  strict Credo, and Dialyzer passed. Dialyzer reported zero errors, skipped
  warnings, or unnecessary skips.
- Elixir tests: 563 tests, zero failures, six skipped. Coverage was 81.47%
  against the enforced 80% threshold; control-plane modules remain in the
  calculation rather than being hidden through new exclusions.
- PostgreSQL result: 17 migrations and 18 public tables.
- `mix hex.audit`: no retired or security-advisory dependencies.
- Worker TypeScript check and dependency audit passed.
- Worker tests: 125 tests, zero failures.
- Docker image build compiled 131 Elixir files successfully.
- All 34 PowerShell blocks in tracked project Markdown parsed without syntax
  errors.

## Isolated runtime acceptance

The acceptance deployment used synthetic file secrets, fake provider
identities, internal-only data and edge networks, and no provider egress.

- Fresh role-split PostgreSQL initialization and all migrations passed. A
  second migration run was a successful no-op.
- The first populated activation correctly refused without a fencing-epoch
  bump; the official bump and resume workflow then succeeded.
- A second concurrent coordinator exited nonzero while the primary remained
  healthy.
- A coordinator configured for fencing epoch 3 exited nonzero against the
  epoch-2 database without changing runtime state.
- A clean coordinator restart advanced the singleton runtime generation once.
- Restarting PostgreSQL caused the documented 660-second fail-closed
  `runtime_quiescence_required` interval. The coordinator then recovered
  automatically on Docker's next bounded-backoff attempt and advanced the
  runtime generation from 2 to 3.
- The final image and current migrator were then installed into the isolated
  deployment. The migrator exited zero and the coordinator became healthy,
  advancing the runtime generation to 4.
- Across all exercises, the one project, repository, work item, queued job,
  delivered outbox event, and four audit-event identities remained unchanged;
  no runs or pull-request projections were created.
- `/healthz` returned only `{"status":"ok","database":"ready"}`.
- Unauthenticated operator and worker paths were rejected without mutation.
  The authenticated dashboard returned `Cache-Control: no-store`, displayed
  the synthetic job, rendered cleanly, and produced no browser warnings or
  errors.

## Backup, security, and remote-ingress gates

- A custom PostgreSQL archive passed `pg_restore --list`, an isolated
  network-none restore, and a second production-role-split restore.
- The role-split restore proved exact migration history and audit evidence,
  application-role transactional DML, append-only audit
  UPDATE/DELETE/TRUNCATE denial, application DDL denial, and migration-role
  ownership.
- Test archive size: 81,696 bytes. SHA-256:
  `1445638B516E26B5D25BEE66DB4FE82B7CE712E0954B250BD79881CB74F2FDC4`.
  This synthetic archive was disposed after verification; it is not a retained
  operational backup.
- Runtime inspection passed nonroot users, read-only root filesystems,
  capability dropping, no-new-privileges, CPU/memory/PID ceilings, bounded
  logs, internal networks, loopback-only raw HTTP, PostgreSQL with no host
  port, and exclusion of Docker socket, Codex profile, SSH state, and host
  workspaces.
- Eleven synthetic secret sources, expanded to 36 exact scan variants
  including PEM body lines, produced zero hits in rendered Compose, container
  inspection, Docker logs, rotating application logs, and full image history.
- The optional remote TLS overlay passed six contract tests, merged-Compose
  preflight, strict-SNI Caddy adaptation, HTTP/1.1 and HTTP/2 restriction,
  immutable proxy identity, nondefault upstream-port propagation, and negative
  fail-closed cases. No listener or real certificate was started.

## Approved Docker Desktop Stage 0 activation

The approved loopback-only Stage 0 deployment is running under Compose project
`symphony-local`. Real GitHub, Linear, and Slack credentials remain absent.

- The coordinator is healthy on `127.0.0.1:4000`; PostgreSQL is healthy with no
  host-published port and an internal-only data network.
- The coordinator runs nonroot with a read-only root filesystem, all Linux
  capabilities dropped, no-new-privileges, bounded PIDs/resources/logs, no
  Docker socket, and no repository or Codex-profile mount.
- The initial migration/recovery procedure completed at fencing epoch 1. The
  final accepted coordinator claimed runtime generation 3 after two clean
  image-replacement restarts.
- `SYMPHONY_OUTBOUND_PROVIDERS_ENABLED=false` is visible in the rendered and
  running configuration. The dashboard shows `Outbound providers blocked`, and
  application logs record every provider loop as an expected pause.
- `/healthz` returned 200 with only database readiness. The dashboard returned
  401 without or with incorrect Basic authentication and 200 with the external
  operator credential. Missing and invalid worker bearers returned 401.
- Project, repository, work-item, job, worker, pull-request-projection, and
  outbox tables all remained empty.
- A live least-privilege probe found and corrected inherited runtime DML on
  Ecto's `public.schema_migrations` ledger. Migration 17 now revokes every
  PostgreSQL 17 table privilege from the runtime role; live SELECT and INSERT
  probes were denied while the migrator still verified all 17 exact versions.
  The role-repair and restore procedures preserve the same boundary.
- Ten external secret files expanded to 31 exact raw, URL-encoded, Base64, and
  Base64url variants produced zero hits across rendered Compose, container
  inspection, daemon logs, rotating application logs, and full image history.
- The first retained archive is 79,989 bytes with SHA-256
  `27F355AF9335D271B5CAE3543E518172C3DBEDC8FE12A7D3977D00D73B90D88E`.
  Its catalog passed, and a labeled network-none restore reproduced 17
  migrations, one system-state row, one audit event, and 18 public tables before
  identity-verified cleanup.

## Cleanup and remaining integration gates

All objects belonging to the isolated acceptance and final clean-room build
projects were label-verified before cleanup. Their temporary containers,
volumes, networks, databases, source copies, and synthetic secrets were removed.
The approved `symphony-local` PostgreSQL, migrator evidence, coordinator, named
data/log volumes, final image, protected external secrets, and verified retained
backup remain in place.

Stage 1 still requires the GitHub App installation and private key, Linear API
key plus project/state/label mapping, Slack incoming webhook and channel, a
RoutePlanner Git working-copy location, and approved worker enrollment. Off-host
backup copying/retention also remains open. Before MacBook/VPN participation,
the owner must separately approve the DNS name, certificate/key, bind address,
host and pfSense rules, and client CA trust.
