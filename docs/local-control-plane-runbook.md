# Local Symphony control-plane runbook

**Applies to:** the Docker Desktop deployment on the Windows development PC

**Future target:** the same containers inside a Linux VM on Proxmox VE

**Security boundary:** commands that create or replace credentials, invalidate
credentials or leases, mutate recovery state, or start/restart/stop/recreate a
deployment are marked `OWNER APPROVAL REQUIRED`. They must not be run until the
owner approves that specific operation. Read-only inspection, local image builds,
and tests do not imply deployment approval.

This runbook operates the PostgreSQL-backed local coordinator. The coordinator
does not run Codex itself. In v1, unattended Codex runs only through the
contained Windows native worker and a dedicated machine-local Codex profile.
macOS and Linux participate through authenticated dashboard reservations and
manual Codex App handoffs unless a future equivalent containment gate is
implemented and passes.

## 1. Deployment prerequisites

- Docker Desktop is running Linux containers with Docker Compose 2.20.0 or
  newer. The deployment uses long-form dependency conditions and `--wait`.
- The repository is on the intended coordinator revision.
- Provider activation additionally requires a GitHub App installed only on
  approved repositories, a Linear API key limited to the coordination
  workspace, and a Slack incoming webhook targeting the selected notification
  channel. These provider accounts may remain unconfigured during isolated
  Stage 0 while the outbound-provider kill switch remains engaged.
- Remote access remains disabled until an HTTPS name and certificate trusted by
  every worker have been configured. IPSec protects the route, but worker
  authentication and HTTPS are still required.

Run all coordinator commands from `elixir/`. Verify Compose itself before
parsing deployment configuration:

```powershell
$ComposeVersionText = docker compose version --short
if ($LASTEXITCODE -ne 0) { throw "Docker Compose is unavailable" }
$ComposeVersion = [version](($ComposeVersionText.Trim()).TrimStart("v").Split("-")[0])
if ($ComposeVersion -lt [version]"2.20.0") {
  throw "Docker Compose 2.20.0 or newer is required; found $ComposeVersionText"
}
```

The only deployment path uses file-backed secrets. Define both Compose files in
every PowerShell session; omitting the second file leaves secret paths unmounted
and startup fails:

```powershell
$ComposeFiles = @("-f", "compose.yaml", "-f", "compose.secrets.yaml")
```

## 2. Secret and configuration preparation

`OWNER APPROVAL REQUIRED` before creating the real `.env`, GitHub App private
key file, worker credential, or any replacement value.

After approval, copy `.env.example` to `.env`; it contains non-secret settings
only. Copy `compose.secrets.yaml.example` to the ignored
`compose.secrets.yaml`. Set `SYMPHONY_SECRET_DIRECTORY` to an absolute directory
outside the repository and generate independent high-entropy values for:

- PostgreSQL bootstrap-admin, migrator, and application passwords;
- the dashboard operator password;
- the Phoenix secret-key base (at least 64 random bytes before encoding).

Create these exact files with no extra explanatory text:

- `postgres_admin_password`
- `postgres_migration_password`
- `postgres_app_password`
- `migration_database_url`, containing
  `ecto://symphony_migrator:URL_ENCODED_PASSWORD@postgres/symphony`
- `app_database_url`, containing
  `ecto://symphony_app:URL_ENCODED_PASSWORD@postgres/symphony`
- `github_app_private_key.pem`
- `linear_api_key`
- `slack_webhook_url`
- `operator_password`
- `secret_key_base`

Then set the non-secret values:

- `SYMPHONY_OUTBOUND_PROVIDERS_ENABLED=false` for isolated Stage 0. This is a
  process-level kill switch checked immediately before every built-in GitHub,
  Linear, and Slack transport. The control-plane default is `false`; legacy
  Symphony defaults to its historical enabled behavior. Never infer provider
  activation from the presence of credential files.
- `GITHUB_APP_ID` and `GITHUB_APP_INSTALLATION_ID`.
- `SYMPHONY_PUBLIC_URL` to the exact dashboard origin used in notifications.
- `SYMPHONY_CHECK_ORIGINS` to the exact trusted browser origin or origins.
- `SYMPHONY_EXPECTED_FENCING_EPOCH=1` for a new database. This is not a secret;
  it is an external rollback interlock and must exactly match PostgreSQL before
  normal control-plane startup. Compose deliberately supplies no default for
  this value.

Do not define `POSTGRES_PASSWORD`, `DATABASE_URL`, provider credentials,
operator password, or session secret directly in `.env` or Compose. The image
entrypoint rejects any direct secret variable that is present alongside its
`*_FILE` source.

For an isolated Stage 0 with no provider configuration, leave the GitHub App
identifiers empty and use non-provider local sentinel files (and a locally
generated, unregistered private key) for the three required provider secret
mounts. The sentinel values must not be real URLs or credentials. Do not reuse
them after activation. The coordinator starts healthy after the database resume
below, displays **Outbound providers blocked**, and rejects every built-in
GitHub, Linear, and Slack request before transport or database access.

Provider activation is a separate `OWNER APPROVAL REQUIRED` configuration
change. Install the reviewed real credentials, set
`SYMPHONY_OUTBOUND_PROVIDERS_ENABLED=true`, render and inspect Compose, and
restart the coordinator. Both this process-level switch and PostgreSQL
`system_state.provider_writes_disabled=false` must allow the request; either
gate blocks all provider reads and writes. Set the switch back to `false` and
restart before credential replacement or provider reconciliation that must not
make network calls.

On Windows, restrict the secret directory and every ancestor to the operator,
SYSTEM, and the Docker Desktop service identity; no broad `Users` or
`Authenticated Users` read access is permitted. On Proxmox/Linux, UID/GID
`10001:10001` must be able to traverse the directory and read the application
URL/provider/operator/session files, while `999:999` must be able to traverse it
and read the three PostgreSQL password files. Do not make the directory or files
world-readable. Compose file secrets are bind-backed on local Docker, so never
assume requested secret ownership was remapped: verify it on the target engine.
Every ancestor directory also needs execute/search permission for the applicable
numeric identity.

After `.env` and the secret override exist, render the base contract and the
actual file-backed contract, then build the single local application image.
These commands do not start services:

```powershell
docker compose -f compose.yaml config --quiet
docker compose @ComposeFiles config --quiet
docker compose @ComposeFiles build migrator coordinator maintenance
if ($LASTEXITCODE -ne 0) { throw "Application image build failed" }
```

The application image has `pull_policy: never`; it can only use the explicitly
built local tag. PostgreSQL has `pull_policy: missing` and an immutable digest.
The Dockerfile pins its frontend, base image, and Hex version. Debian package
indexes and the `mix local.rebar` installer are still resolved at build time, so
this is a reviewed-input build, not a claim of bit-for-bit reproducibility.
Retain the rendered configuration, image IDs, and build log with pilot evidence.

The pinned PostgreSQL image currently uses numeric UID/GID `999:999`; keep
`POSTGRES_UID=999` and `POSTGRES_GID=999` unless inspection of a deliberately
reviewed replacement image proves otherwise. Compose drops every Linux
capability, uses a read-only root filesystem, grants write access only to the
database volume and bounded runtime `tmpfs` mounts, and publishes no PostgreSQL
host port. PostgreSQL `/tmp` is 256 MiB by default rather than the prior 16 MiB
limit; database data and large backup archives never use it. Docker daemon logs
are bounded by size and file count. A UID/GID, mount, or logging-limit change is
a reviewed deployment change, not a runtime workaround.

`OWNER APPROVAL REQUIRED` before the following one-shot container preflight,
because it creates temporary containers. It proves the current Docker engine
actually exposes each file to the intended numeric identity without printing
contents:

```powershell
docker compose @ComposeFiles run --rm --no-deps --entrypoint sh migrator -eu -c `
  'test "$(id -u)" = 10001; test -x /run/secrets; test -r /run/secrets/migration_database_url'
if ($LASTEXITCODE -ne 0) { throw "UID 10001 cannot read the migration URL secret" }
docker compose @ComposeFiles run --rm --no-deps --entrypoint sh coordinator -eu -c `
  'test "$(id -u)" = 10001; for f in app_database_url github_app_private_key linear_api_key slack_webhook_url operator_password secret_key_base; do test -r "/run/secrets/$f"; done'
if ($LASTEXITCODE -ne 0) { throw "UID 10001 cannot read every coordinator secret" }
docker compose @ComposeFiles run --rm --no-deps --entrypoint sh postgres -eu -c `
  'test "$(id -u)" = 999; test -x /run/secrets; for f in postgres_admin_password postgres_migration_password postgres_app_password; do test -r "/run/secrets/$f"; done'
if ($LASTEXITCODE -ne 0) { throw "UID 999 cannot read every PostgreSQL secret" }
```

Define this evidence helper in every PowerShell session that performs an initial
migration or update. It proves that the one-shot container was newly created
after the recorded start boundary, used the currently built application image,
exited successfully, and applied exactly the migrations embedded in that image.
The helper creates only one network-disabled, read-only inspection container and
prints no credential or database content:

```powershell
function Assert-CurrentMigratorEvidence {
  param(
    [Parameter(Mandatory = $true)][datetime]$StartedAfterUtc,
    [AllowEmptyString()][string]$PreviousContainerId = ""
  )

  $RenderedDeployment = docker compose @ComposeFiles --profile maintenance `
    config --format json
  if ($LASTEXITCODE -ne 0) { throw "Could not render the current deployment" }
  $DeploymentConfig = $RenderedDeployment | ConvertFrom-Json -ErrorAction Stop
  $ApplicationImage = [string]$DeploymentConfig.services.migrator.image
  if (-not $ApplicationImage) { throw "Rendered migrator image is missing" }

  $ApplicationImageId = (docker image inspect --format '{{.Id}}' `
    $ApplicationImage | Out-String).Trim()
  if ($LASTEXITCODE -ne 0 -or -not $ApplicationImageId) {
    throw "Could not resolve the current application image ID"
  }

  $MigratorId = (docker compose @ComposeFiles ps --all --quiet migrator | `
    Out-String).Trim()
  if ($LASTEXITCODE -ne 0 -or -not $MigratorId) {
    throw "Migrator completion evidence is missing"
  }
  if ($PreviousContainerId -and $MigratorId -ceq $PreviousContainerId) {
    throw "Migrator was not force-recreated"
  }

  $MigratorInspectText = docker container inspect $MigratorId
  if ($LASTEXITCODE -ne 0) { throw "Could not inspect the migrator container" }
  $MigratorInspect = @(($MigratorInspectText | ConvertFrom-Json -ErrorAction Stop))[0]
  $MigratorStartedAt = [DateTimeOffset]::Parse(
    [string]$MigratorInspect.State.StartedAt
  ).UtcDateTime

  if ($MigratorInspect.State.Status -cne "exited" -or
      [int]$MigratorInspect.State.ExitCode -ne 0 -or
      [string]$MigratorInspect.Image -cne $ApplicationImageId -or
      $MigratorStartedAt -lt $StartedAfterUtc) {
    throw "Migrator evidence does not match the current image, start boundary, and successful exit"
  }

  $ExpectedMigrationVersions = @(docker run --rm --network none --read-only `
    --cap-drop ALL --security-opt no-new-privileges=true --user 10001:10001 `
    --entrypoint sh $ApplicationImageId -eu -c `
    'for path in /opt/symphony/priv/repo/migrations/*.exs; do name="${path##*/}"; version="${name%%_*}"; case "$version" in ""|*[!0-9]*) exit 65;; esac; printf "%s\n" "$version"; done' | `
    ForEach-Object { $_.Trim() } | Where-Object { $_ })
  if ($LASTEXITCODE -ne 0 -or $ExpectedMigrationVersions.Count -eq 0) {
    throw "Could not read the current image migration manifest"
  }

  $AppliedMigrationVersions = @(docker compose @ComposeFiles exec -T postgres `
    sh -eu -c `
    'PGPASSWORD="$(cat "$SYMPHONY_MIGRATION_PASSWORD_FILE")"; export PGPASSWORD; exec psql --host 127.0.0.1 --no-password --username "$SYMPHONY_MIGRATION_ROLE" --dbname "$POSTGRES_DB" --tuples-only --no-align --command="SELECT version::text FROM schema_migrations ORDER BY version"' | `
    ForEach-Object { $_.Trim() } | Where-Object { $_ })
  if ($LASTEXITCODE -ne 0 -or $AppliedMigrationVersions.Count -eq 0) {
    throw "Could not read applied migration versions"
  }

  if (($ExpectedMigrationVersions -join "`n") -cne
      ($AppliedMigrationVersions -join "`n")) {
    throw "Applied migrations do not exactly match the current application image"
  }

  [pscustomobject]@{
    MigratorContainerId = $MigratorId
    ApplicationImageId = $ApplicationImageId
    MigratorStartedAtUtc = $MigratorStartedAt.ToString("o")
    MigrationCount = $ExpectedMigrationVersions.Count
  }
}
```

For loopback-only Docker Desktop evaluation, keep:

```dotenv
SYMPHONY_PUBLIC_URL=http://127.0.0.1:4000
SYMPHONY_CHECK_ORIGINS=http://127.0.0.1:4000,http://localhost:4000
SYMPHONY_COOKIE_SECURE=false
```

Compose hard-codes the raw HTTP application publication to `127.0.0.1`; a LAN,
VPN, wildcard, or environment-selected direct bind is not representable. Remote
worker configuration rejects non-loopback HTTP. For any LAN/VPN access, deploy
a separately reviewed TLS reverse proxy on the same Docker/VM host. It alone
publishes HTTPS to the approved LAN/VPN interface and forwards to the loopback
application port (or, when containerized, to the coordinator only on the local
edge network). Keep the raw application port loopback-only, set the public URL
and allowed origin to the proxy's `https://...` origin, set
`SYMPHONY_COOKIE_SECURE=true`, and restrict proxy port 443 with host and pfSense
firewalls.

Do not commit `.env`, key files, worker credentials, database dumps, or Codex
profiles. The coordinator container intentionally has no Codex profile, Docker
socket, SSH directory, Git binary, Node.js runtime, or repository workspace
mount.

## 3. Start and verify the coordinator

Migration `20260824000011` deliberately creates the singleton system state in
maintenance with provider writes disabled. A new installation therefore needs
one explicit first activation. Start only PostgreSQL, apply migrations, inspect
the credential-free state, and resume epoch 1 while the coordinator is offline:

`OWNER APPROVAL REQUIRED` for this initial deployment, migration, recovery
resume, and service start. After approval, use the exact `$ComposeFiles` array
validated in section 2:

```powershell
docker compose @ComposeFiles build migrator coordinator maintenance
if ($LASTEXITCODE -ne 0) { throw "Application image build failed" }
docker compose @ComposeFiles up --detach --wait --wait-timeout 120 postgres
if ($LASTEXITCODE -ne 0) { throw "PostgreSQL did not become healthy" }
docker compose @ComposeFiles stop coordinator
$RunningCoordinator = docker compose @ComposeFiles ps --quiet --status running coordinator
if ($LASTEXITCODE -ne 0 -or $RunningCoordinator) {
  throw "Coordinator must be confirmed stopped before migration"
}
$PreviousMigratorId = (docker compose @ComposeFiles ps --all --quiet migrator | `
  Out-String).Trim()
if ($LASTEXITCODE -ne 0) { throw "Could not inspect the prior migrator" }
$MigrationStartedAfterUtc = [DateTime]::UtcNow
docker compose @ComposeFiles up --no-deps --force-recreate `
  --abort-on-container-exit --exit-code-from migrator migrator
if ($LASTEXITCODE -ne 0) { throw "Database migration failed" }
$MigrationEvidence = Assert-CurrentMigratorEvidence `
  -StartedAfterUtc $MigrationStartedAfterUtc `
  -PreviousContainerId $PreviousMigratorId
$MigrationEvidence | Format-List
docker compose @ComposeFiles --profile maintenance run --rm --no-deps maintenance `
  mix symphony.recovery.status
if ($LASTEXITCODE -ne 0) { throw "Recovery status failed" }
```

The bootstrap superuser initializes PostgreSQL and creates roles only when
`postgres_data` is empty. It never reaches the application containers. The
non-superuser migrator owns the database and `public` schema, creates migration
objects, and grants future table DML/sequence/type use to the runtime role by
default privileges. The runtime `symphony_app` role has only database connect,
schema usage, table DML, and sequence/type use; it cannot create schemas/tables,
manage roles, create databases, bypass RLS, or run migrations. The migrator also
receives the non-secret `SYMPHONY_APP_ROLE` setting. A final hardening migration
strictly validates and quotes that configurable identifier, then revokes every
privilege from the runtime role on `public.schema_migrations`; the role-init
script preserves the same denial if it is deliberately rerun after migrations.

Do not point this Compose revision at a volume initialized by the earlier
single-role layout and assume the init script will run: PostgreSQL executes
`docker-entrypoint-initdb.d` only for empty `PGDATA`. An existing database needs
a separately reviewed owner-preserving role/ownership conversion or a verified
backup restored into a clean volume. The init script grants access to existing
tables if deliberately rerun, but it does not reassign legacy object ownership.
Likewise, replacing a password file does not rotate an already-created database
role. Password rotation must alter the role while the coordinator is stopped,
update the matching raw-password and URL files as one approved change, validate,
and only then restart.

`OWNER APPROVAL REQUIRED` before the initial resume because it enables the
PostgreSQL half of the provider gate. In isolated Stage 0 the independent
`SYMPHONY_OUTBOUND_PROVIDERS_ENABLED=false` transport gate remains closed, so
the coordinator can become healthy without making a provider request. After
reviewing the status output:

```powershell
docker compose @ComposeFiles --profile maintenance run --rm --no-deps maintenance `
  mix symphony.recovery.resume `
  --expected-epoch 1 `
  --actor owner:initial-activation `
  --confirm-control-plane-stopped `
  --confirm-provider-state-reconciled `
  --confirm-enable-provider-writes
if ($LASTEXITCODE -ne 0) { throw "Initial recovery resume failed" }
docker compose @ComposeFiles up --detach --wait --wait-timeout 120 coordinator
if ($LASTEXITCODE -ne 0) { throw "Coordinator did not become healthy" }
docker compose @ComposeFiles ps
docker compose @ComposeFiles logs --tail 100 coordinator
```

`docker compose logs` contains only daemon-captured output. After startup the
application removes its console handler and writes bounded rotating files under
`/var/log/symphony/log/`, so inspect both surfaces. The following check reads
secret values only into the current PowerShell process, never prints them, and
fails if an exact value, escaped multiline value, or nonblank private-key line
appears in either retained surface. Run it after startup and repeat it after the
pilot smoke path:

```powershell
if (-not $env:SYMPHONY_SECRET_DIRECTORY -or
    -not [IO.Path]::IsPathFullyQualified($env:SYMPHONY_SECRET_DIRECTORY)) {
  throw "SYMPHONY_SECRET_DIRECTORY must be an absolute path"
}
$SecretDirectory = [IO.Path]::GetFullPath($env:SYMPHONY_SECRET_DIRECTORY)
$SecretFileNames = @(
  "postgres_admin_password",
  "postgres_migration_password",
  "postgres_app_password",
  "migration_database_url",
  "app_database_url",
  "github_app_private_key.pem",
  "linear_api_key",
  "slack_webhook_url",
  "operator_password",
  "secret_key_base"
)
$SecretNeedles = [System.Collections.Generic.List[object]]::new()

foreach ($SecretFileName in $SecretFileNames) {
  $SecretPath = Join-Path $SecretDirectory $SecretFileName
  if (-not (Test-Path -LiteralPath $SecretPath -PathType Leaf)) {
    throw "Required secret file is absent: $SecretFileName"
  }
  $SecretValue = [IO.File]::ReadAllText($SecretPath).TrimEnd([char[]]"`r`n")
  $NormalizedSecret = $SecretValue.Replace("`r`n", "`n").Replace("`r", "`n")
  if ($NormalizedSecret.Length -lt 8) {
    throw "Secret is too short for safe canary validation: $SecretFileName"
  }
  $SecretNeedles.Add([pscustomobject]@{
    Source = $SecretFileName
    Value = $NormalizedSecret
  })
  if ($NormalizedSecret.Contains("`n")) {
    $SecretNeedles.Add([pscustomobject]@{
      Source = $SecretFileName
      Value = $NormalizedSecret.Replace("`n", "\n")
    })
    foreach ($SecretLine in $NormalizedSecret.Split("`n")) {
      if ($SecretLine.Trim().Length -ge 8) {
        $SecretNeedles.Add([pscustomobject]@{
          Source = $SecretFileName
          Value = $SecretLine
        })
      }
    }
  }
}

$DaemonLogText = (docker compose @ComposeFiles logs --no-color `
  postgres migrator coordinator | Out-String)
if ($LASTEXITCODE -ne 0) { throw "Could not read retained Docker daemon logs" }
$ApplicationLogText = (docker compose @ComposeFiles exec -T coordinator `
  sh -eu -c `
  'found=0; for path in /var/log/symphony/log/symphony.log*; do [ -f "$path" ] || continue; case "$path" in *.idx|*.siz) continue;; esac; found=1; cat "$path"; done; [ "$found" -eq 1 ]' | `
  Out-String)
if ($LASTEXITCODE -ne 0) { throw "Could not read rotating application logs" }

$DaemonLogText = $DaemonLogText.Replace("`r`n", "`n").Replace("`r", "`n")
$ApplicationLogText = $ApplicationLogText.Replace("`r`n", "`n").Replace("`r", "`n")
foreach ($Needle in $SecretNeedles) {
  if ($DaemonLogText.Contains([string]$Needle.Value) -or
      $ApplicationLogText.Contains([string]$Needle.Value)) {
    throw "Secret material from $($Needle.Source) appeared in retained logs"
  }
}

$SecretNeedles.Clear()
$SecretNeedles = $null
$SecretValue = $null
$NormalizedSecret = $null
$SecretLine = $null
$Needle = $null
$DaemonLogText = $null
$ApplicationLogText = $null
Write-Host "Docker daemon and rotating application logs contain no configured secret canary"
```

The resume command refuses unless the row records a fencing bump later than the
recovery-entry epoch. The migration seeds epoch 1 with an initial entry epoch of
0, so only this first activation can resume without running `bump_epoch`.

Expected results:

- `postgres` is healthy but has no host-published port.
- `coordinator` is healthy and its raw HTTP port is published only on
  `127.0.0.1`.
- `http://127.0.0.1:4000/healthz` returns a small health response without
  privileged data.
- `/control-plane` returns `401` without Basic authentication and the dashboard
  with the configured operator credential. The dashboard shows **Outbound
  providers blocked** while the Stage 0 kill switch is false.

Useful read-only checks:

```powershell
docker compose @ComposeFiles exec -T postgres pg_isready `
  -U symphony_app -d symphony
docker compose @ComposeFiles exec -T coordinator /usr/local/bin/symphony-healthcheck
Invoke-WebRequest -UseBasicParsing http://127.0.0.1:4000/healthz | `
  Select-Object StatusCode, Content
```

The health check performs HTTP only. Do not use `mix run` for an in-container
health check: without `--no-start` it attempts to start a second application and
can contend for runtime authority.

Ordinary restart recovery is a deployment operation and is `OWNER APPROVAL
REQUIRED`:

```powershell
docker compose @ComposeFiles restart coordinator
docker compose @ComposeFiles ps
```

An ordinary restart does not change the fencing epoch. Startup fails closed if
the singleton row is missing, recovery or maintenance is active, provider writes
remain disabled, or `SYMPHONY_EXPECTED_FENCING_EPOCH` does not exactly match the
database.

A PostgreSQL or Docker-daemon failure is intentionally different from a clean
coordinator restart. If the runtime-lock connection disappears before the
coordinator can record a clean shutdown, a replacement runtime refuses with
`runtime_quiescence_required` until 660 seconds after the last database
heartbeat. This 11-minute bound covers the longest privileged provider call
plus teardown time, so an old process and a replacement cannot both act. The
`unless-stopped` policy retries with bounded Docker backoff; do not clear the
runtime row, bump the epoch, or run recovery commands merely to shorten the
wait. After the bound, require the same container to become healthy, verify
that `runtime_generation` advanced exactly once, and confirm durable job, run,
outbox, pull-request, and audit identities did not duplicate. If health has not
returned after 12 minutes, stop and diagnose before any manual recovery.

Never use `docker compose @ComposeFiles down --volumes` for routine maintenance; it deletes
the named PostgreSQL volume.

## 4. Provision RoutePlanner

Project provisioning writes durable non-secret configuration. Obtain the exact
GitHub `owner/repository`, numeric repository ID, default branch, Linear project
slug, dispatch states, dispatch label, and required worker capabilities first.

Example only:

```powershell
docker compose @ComposeFiles exec coordinator mix symphony.project.provision `
  --name RoutePlanner `
  --slug route-planner `
  --github-repository OWNER/REPOSITORY `
  --github-repository-id 123456789 `
  --default-branch main `
  --linear-project route-planner `
  --linear-sync `
  --linear-state Todo `
  --linear-label codex `
  --linear-capability route-planner `
  --actor owner@example.test `
  --confirm-project-config
```

The command deliberately requires a positive immutable GitHub repository ID
and at least one explicit Linear state gate when polling is enabled. The trusted
operator actor, project configuration, exact canonical GitHub clone identity,
and a sanitized settings digest are appended to the audit log in the same
transaction as the project and first repository. Missing confirmation or an
invalid actor writes nothing. Linear can create only ordinary `agent` jobs. It
cannot derive merge, deploy, destructive, or secret-change jobs from issue
text, labels, or comments.

Test the mapping with a scratch Linear issue before enabling a production work
item. Keep `network_access` false. The unattended v1 Windows worker rejects
network-enabled Codex jobs until a coordinator-managed allowlisting proxy and
its enforcement tests exist; use a manual reservation when a task requires
model-command network access.

### 4.1 Add a later repository to the project

After the iOS or Android repository layout is chosen, add its exact GitHub
identity without recreating the RoutePlanner project:

```powershell
docker compose @ComposeFiles exec coordinator mix symphony.repository.provision `
  --project-slug route-planner `
  --github-repository OWNER/ROUTEPLANNER-IOS `
  --github-repository-id 987654321 `
  --default-branch main `
  --actor owner@example.test `
  --confirm-repository-config
```

The command accepts only a bounded `owner/repository` name, derives the exact
credential-free `https://github.com/owner/repository.git` clone URL, and stores
a positive immutable GitHub repository ID. It performs one local PostgreSQL
transaction and appends operator-attributed audit evidence; it does not call
GitHub or alter the GitHub App installation. Installing the App on the new
repository and expanding a native worker's exact repository allowlist are
separate reviewed configuration changes. Use a trusted operator identity for
`--actor`; never copy it from Linear or other provider-controlled text.

### 4.2 Add an explicit cross-project or cross-repository prerequisite

Once both jobs exist, make the downstream job depend on the prerequisite job:

```powershell
docker compose @ComposeFiles exec coordinator mix symphony.job.add_dependency `
  --job-id DOWNSTREAM_JOB_UUID `
  --depends-on-job-id PREREQUISITE_JOB_UUID `
  --actor owner@example.test `
  --confirm-dependency
```

The direction is exact: `--job-id` is blocked by
`--depends-on-job-id`. Both values must be UUIDs for existing jobs. The
transaction locks the endpoint jobs, rejects duplicate, self-referential, and
cyclic edges, and writes audit evidence only when the edge commits. The task
does not infer dependencies from issue prose and does not call Linear or
GitHub.

## 5. Enroll the Windows native worker

Worker enrollment creates a credential and is therefore `OWNER APPROVAL
REQUIRED`.

Before provisioning, create or select a dedicated local standard-user account
used only by this worker. Confirm it is not a member of `Administrators`,
`docker-users`, or any other host-administration group; no ham-radio, Docker,
interactive Codex App, or unrelated service process may share it. Grant that
account exclusive control of the workspace, worker-state, and dedicated Codex
profile roots, but no access to coordinator/provider secrets. Installing Git at
the required fixed location or changing account/group membership is a separate
owner-approved host change.

After approval, run once:

```powershell
docker compose @ComposeFiles exec coordinator mix symphony.worker.provision `
  --name windows-routeplanner `
  --host windows-development `
  --platform win32 `
  --capability route-planner `
  --capability windows `
  --repository-id PROJECT_REPOSITORY_UUID `
  --max-concurrency 1 `
  --actor owner@example.test `
  --confirm-secret-update
```

The JSON result contains the credential exactly once. Put it only in the native
worker account's protected environment or secret store. Copy the control-plane
`repositoryId` returned by project provisioning into
`PROJECT_REPOSITORY_UUID`; this is not the numeric GitHub repository ID. The
provisioned name, platform, canonical lowercase capability set, repository
scope, and maximum concurrency are authoritative. Capability names must match
`[a-z0-9][a-z0-9._-]{0,99}`. On every registration the worker must send the
exact name, platform, capability set, and maximum concurrency. Repository scope
is not a worker claim: the coordinator reads it only from its operator-managed
PostgreSQL rows and combines it with the registered capability policy. Changing
the worker's local environment therefore cannot grant a new capability or
repository. A new worker is deliberately offline, drained, and pending first
registration. Worker creation and sanitized operator-attributed audit evidence
commit atomically; neither the bearer nor its digest is copied into audit
metadata.

New worker bearers use the recognizable `symw_v1_` prefix plus 48 random bytes
so secret guards can reject an accidental paste. Authentication temporarily
continues to accept an already-provisioned unprefixed bearer by digest for
upgrade compatibility, but every such bearer must be rotated with the approved
`symphony.worker.rotate` procedure before rollout. Rotation leaves the worker
drained and offline until the new value is installed, exact registration
succeeds, and the operator explicitly resumes it.

Revocation or rotation cancels each active run and moves its job to
`reconciliation_required`, even when attempts remain. Do not create a replacement
job until the job's exact repository and `codex/*` branch have been checked for
an already-pushed commit or pull request; credential fencing cannot revoke an
installation token that GitHub already issued. Preserve the original job's
identity and attempt history as the audit record; after inspection, record only
its terminal reconciliation disposition. If neither branch nor pull request
exists, create a new, separately identified Linear work item and record the
original job UUID in its description or coordination message. If a branch or
pull request exists, keep automated work blocked and complete or close that
external work through the ordinary owner-reviewed GitHub/Linear process after
recording its exact URL and head commit. Never change the original job back to
`queued`.

The dashboard shows the newest 100 reconciliation rows. List the first bounded
batch without mutating it:

```powershell
docker compose @ComposeFiles exec coordinator mix symphony.job.reconciliation.list `
  --limit 100 `
  --offset 0
```

The task accepts only offset zero and rejects every nonzero offset because rows
leave the active set as their terminal dispositions are recorded. Review and
resolve only the listed job IDs, then rerun this exact offset-zero command. Never
increase the offset; continue until a fresh result has an empty `jobs` array.
The JSON `drainMode` and `operatorInstruction` fields repeat this contract.
Record each original job UUID when creating any separately identified
replacement work.

After the owner has completed and recorded the GitHub/Linear inspection, give
the original row a terminal disposition. This command does not call GitHub,
create replacement work, or requeue the original job:

```powershell
docker compose @ComposeFiles exec coordinator mix symphony.job.reconciliation.resolve `
  --job-id ORIGINAL_JOB_UUID `
  --disposition replacement_created `
  --reference NEW_LINEAR_IDENTIFIER `
  --actor owner@example.test `
  --confirm-reconciliation-disposition
```

The other fixed dispositions are `external_work_adopted` and `no_retry`. Use an
exact non-secret Linear identifier, GitHub pull-request URL, or operator record
identifier for `--reference`. The transaction marks only the original job
`canceled` and appends its actor, disposition, reference, prior error, and
attempt count to the immutable audit log.

On the worker machine:

```powershell
Push-Location ..\worker
corepack enable
pnpm install --frozen-lockfile
pnpm run build
```

Run these commands and the worker itself as that dedicated account. Before
enrollment, `Get-Command git.exe` must resolve exactly to
`C:\Program Files\Git\cmd\git.exe`; the runtime rejects another location even if
it appears otherwise trusted.

Create a dedicated Codex profile that is not the interactive user's default
`.codex` directory, log that profile in locally, and set the non-secret values
only in the dedicated worker account's current PowerShell process. The worker
does not load `.env`; do not put its bearer in the repository, a script, command
history, or a service definition:

```powershell
$env:SYMPHONY_COORDINATOR_URL = 'http://127.0.0.1:4000'
$env:SYMPHONY_WORKER_NAME = 'windows-routeplanner'
$env:SYMPHONY_WORKSPACE_ROOT = 'D:\symphony-workspaces'
$env:SYMPHONY_WORKER_STATE_ROOT = 'D:\symphony-worker-state'
$env:SYMPHONY_CODEX_HOME = 'D:\symphony-codex-profile'
$env:SYMPHONY_ALLOWED_GITHUB_REPOSITORIES = 'OWNER/REPOSITORY'
$env:SYMPHONY_WORKER_CAPABILITIES = 'route-planner,windows'
$env:SYMPHONY_WORKER_MAX_CONCURRENCY = '1'
$env:SYMPHONY_WORKER_JOB_ACTIVE_PROCESS_LIMIT = '64'
$env:SYMPHONY_WORKER_JOB_CPU_PERCENT = '50'
$env:SYMPHONY_WORKER_JOB_MEMORY_MB = '8192'
$env:SYMPHONY_WORKER_TURN_TIMEOUT_MS = '1800000'

New-Item -ItemType Directory -Force -Path $env:SYMPHONY_CODEX_HOME | Out-Null
$PreviousCodexHome = $env:CODEX_HOME
try {
  $env:CODEX_HOME = $env:SYMPHONY_CODEX_HOME
  pnpm exec codex login
  pnpm exec codex login status
} finally {
  if ($null -eq $PreviousCodexHome) {
    Remove-Item Env:CODEX_HOME -ErrorAction SilentlyContinue
  } else {
    $env:CODEX_HOME = $PreviousCodexHome
  }
}
```

For a remote Mac, use the authenticated dashboard's manual handoff path for the
v1 pilot. Do not start an unattended native Mac worker until the implemented
deterministic Seatbelt preflight positively proves protected-path and parent-
process isolation and verifies that no sandbox descendant survives a turn. Once
that gate exists and passes, use the trusted HTTPS LAN/VPN name and configure
exactly the approved capabilities, for example `macos` and `xcode`. A Mac worker
initiates outbound requests and does not require an inbound firewall opening.

Start in the foreground for the pilot only after the owner approves the host-level
Windows sandbox preflight. The worker then requires the elevated, different-SID
Codex sandbox and proves protected-path, direct process-memory, loopback-network,
and Job Object isolation before registration; an unelevated or inconclusive
result stops:

```powershell
$WorkerToken = Read-Host 'Coordinator-issued worker token' -AsSecureString
$env:SYMPHONY_WORKER_TOKEN =
  [System.Net.NetworkCredential]::new('', $WorkerToken).Password
try {
  pnpm start
} finally {
  Remove-Item Env:SYMPHONY_WORKER_TOKEN -ErrorAction SilentlyContinue
  $WorkerToken.Dispose()
  Pop-Location
}
```

Confirm exact registration and heartbeat in the dashboard, then explicitly
resume the worker from the dashboard or `symphony.worker.resume` task before
making a Linear issue eligible. Install it as a background service only after
the foreground pilot and drain/restart tests pass.

## 6. Expected automated path

For an eligible Linear issue, the safe path is:

1. Linear polling stores a bounded issue snapshot and resolves the current
   default-branch commit through the repository-scoped GitHub App identity.
2. PostgreSQL creates one repository-specific job.
3. One compatible worker claims it using an atomic fenced lease.
4. The worker initializes a credential-free workspace, fetches through an
   ephemeral sanitized bare transport under its private state root using an
   on-demand read token, creates only the assigned `codex/*` branch, and starts
   the Codex SDK with machine-local authentication.
5. The worker tests, stages the proposed commit, and runs a bounded fail-closed
   added-content scan for its per-start canary and high-confidence credentials.
6. After the turn ends, the worker verifies that the complete Codex sandbox
   process tree is gone. Only then may it commit, obtain a fresh write token,
   push the exact feature ref, and verify the remote head.
7. The coordinator creates or reconciles one draft pull request, posts the
   configured Linear update, and notifies Slack.
8. Merge, deployment, destructive operations, and secret changes remain
   deliberately unavailable in the first release. The generic approval records
   do not activate an executor for those operations.

GitHub draft-PR creation reconciles to one repository/head/base identity.
Linear comments and Slack notifications are advisory at-least-once deliveries:
Linear embeds a stable event marker and Slack displays a stable delivery ID so
an ambiguous-success retry is recognizable. Neither delivery can change the
job result.

Every Codex turn receives bounded durable job and direct-prerequisite messages
before it starts. A successful run automatically publishes a next-agent
handoff. New operator messages are not injected into an already-running SDK
turn; they become context for the next run/turn.

Use the **Next-turn message** form on a dashboard job to queue bounded operator
context. The server binds the authenticated operator identity, rejects likely
secret material, and makes a retried form submission idempotent. Worker
questions addressed to the operator appear in **Operator inbox** and remain
unacknowledged until the operator selects **Acknowledge**; both actions are
audited. Do not use either message surface for credentials.

Binary additions are not auto-published in v1. An iOS/Android task that changes
PNG assets, binary asset-catalog payloads, archives, or other non-text files
must preserve its workspace and use the manual handoff/owner-review path.

If a lease is lost or a push result is ambiguous, never manually requeue the
original job. Reconcile GitHub and the worker workspace, record a terminal
disposition on the original, and create separately identified replacement work
only when the owner review determines that more execution is needed.

## 7. Stop, update, and recover

Stopping or updating the deployment is `OWNER APPROVAL REQUIRED`. A safe stop
that preserves data is:

```powershell
docker compose @ComposeFiles stop coordinator
if ($LASTEXITCODE -ne 0) { throw "Coordinator stop failed" }
$RunningCoordinator = docker compose @ComposeFiles ps --quiet --status running coordinator
if ($LASTEXITCODE -ne 0 -or $RunningCoordinator) {
  throw "Coordinator is still running"
}
docker compose @ComposeFiles stop postgres
if ($LASTEXITCODE -ne 0) { throw "PostgreSQL stop failed" }
```

Update procedure:

1. Drain workers and confirm no active run or nonterminal manual reservation in
   the dashboard. Complete, release, cancel, or explicitly reconcile every
   reservation before a schema migration; an older attempt has no frozen
   context manifest.
2. Create and verify a fresh database backup.
3. Build the new application image explicitly.
4. Stop the coordinator and confirm no coordinator container is running.
5. Run the one-shot data-network-only migrator and require successful exit.
6. Start the coordinator, which also refuses to start unless its migrator
   dependency completed successfully. The entrypoint never applies migrations.
7. Check health, migrations, failed outbox deliveries, and worker heartbeats.
8. Re-enable Linear eligibility or workers only after reconciliation.

After the backup in section 8 is verified, perform steps 3 through 7 with exact
exit checks. First redefine `Assert-CurrentMigratorEvidence` from section 2 in
the current PowerShell session:

```powershell
docker compose @ComposeFiles build migrator coordinator maintenance
if ($LASTEXITCODE -ne 0) { throw "Application image build failed" }
docker compose @ComposeFiles stop coordinator
if ($LASTEXITCODE -ne 0) { throw "Coordinator stop failed" }
$RunningCoordinator = docker compose @ComposeFiles ps --quiet --status running coordinator
if ($LASTEXITCODE -ne 0 -or $RunningCoordinator) {
  throw "Coordinator must be confirmed stopped before migration"
}
docker compose @ComposeFiles up --detach --wait --wait-timeout 120 postgres
if ($LASTEXITCODE -ne 0) { throw "PostgreSQL did not become healthy" }
$PreviousMigratorId = (docker compose @ComposeFiles ps --all --quiet migrator | `
  Out-String).Trim()
if ($LASTEXITCODE -ne 0) { throw "Could not inspect the prior migrator" }
$MigrationStartedAfterUtc = [DateTime]::UtcNow
docker compose @ComposeFiles up --no-deps --force-recreate `
  --abort-on-container-exit --exit-code-from migrator migrator
if ($LASTEXITCODE -ne 0) { throw "Database migration failed" }
$MigrationEvidence = Assert-CurrentMigratorEvidence `
  -StartedAfterUtc $MigrationStartedAfterUtc `
  -PreviousContainerId $PreviousMigratorId
$MigrationEvidence | Format-List
docker compose @ComposeFiles up --detach --wait --wait-timeout 120 coordinator
if ($LASTEXITCODE -ne 0) {
  throw "Current migrator dependency failed or coordinator did not become healthy"
}
docker compose @ComposeFiles exec -T coordinator /usr/local/bin/symphony-healthcheck
if ($LASTEXITCODE -ne 0) { throw "Coordinator health check failed" }
```

### Reconcile a failed or aborted migration latch

The durable `migration_in_progress` latch is never cleared automatically. Use
this procedure only when recovery status shows a latched failed/aborted
migration and only after inspecting the migration logs and operation ID,
reconciling the actual schema and `schema_migrations` history, and proving the
backup/restore state is usable. The command does not repair a schema, restore a
backup, or rerun a migration.

Keep the coordinator stopped and confirm it remains stopped as shown above.
`OWNER APPROVAL REQUIRED` after the schema and backup evidence has been reviewed:

```powershell
docker compose @ComposeFiles --profile maintenance run --rm --no-deps maintenance `
  mix symphony.recovery.reconcile_migration `
  --expected-epoch CURRENT_POSITIVE_EPOCH `
  --actor owner:<name> `
  --confirm-control-plane-stopped `
  --confirm-schema-and-backup-reconciled `
  --confirm-clear-migration-latch
if ($LASTEXITCODE -ne 0) { throw "Migration-latch reconciliation was refused" }
docker compose @ComposeFiles --profile maintenance run --rm --no-deps maintenance `
  mix symphony.recovery.status
if ($LASTEXITCODE -ne 0) { throw "Recovery status failed" }
```

The reconciliation task acquires the exclusive runtime advisory lock, locks and
checks the durable system-state row, verifies that the recorded migration
backend no longer holds the runtime lock, enforces runtime quiescence, and audits
the latch clear. A missing latch, live migration backend, non-quiescent runtime,
missing confirmation, or mismatch between `--expected-epoch` and the locked row
refuses without clearing anything. Never replace this procedure with a raw SQL
`UPDATE`. Rerunning the migrator is a later, separately approved step after the
post-clear status has been reviewed.

Database unavailability must stop claims, lease renewals, approvals, and
provider mutations. Preserve a worker workspace and its local commit until the
coordinator has recovered; do not infer completion from a disconnected UI.

### Existing-worker repository scope changes

Changing an enrolled worker's exact repository allowlist is an explicit
`OWNER APPROVAL REQUIRED` operator action. First drain the worker, wait until
the dashboard shows no running job for that worker, stop its native process,
and reconcile any retained workspace. Then add or remove one control-plane
repository UUID:

```powershell
docker compose @ComposeFiles exec coordinator mix symphony.worker.repository-scope `
  --add `
  --worker-id WORKER-UUID `
  --repository-id REPOSITORY-UUID `
  --actor owner@example.test `
  --confirm-worker-scope-change

docker compose @ComposeFiles exec coordinator mix symphony.worker.repository-scope `
  --remove `
  --worker-id WORKER-UUID `
  --repository-id REPOSITORY-UUID `
  --actor owner@example.test `
  --confirm-worker-scope-change
```

The task locks the worker before the repository so it serializes with job
claims. It refuses a worker that is not draining or that still has any running
job, and it returns fixed errors for a duplicate add or missing remove. The
scope mutation and operator-attributed audit event commit in one PostgreSQL
transaction. It does not call GitHub, change the GitHub App installation, or
alter the native worker's local allowlist.

While the worker remains stopped, make its
`SYMPHONY_ALLOWED_GITHUB_REPOSITORIES` value match the intended exact
`owner/repository` set. Restart it, verify its identity and heartbeat, and
resume it only after the database scope, local allowlist, and retained
workspaces have all been reviewed. Adding a database scope does not install the
GitHub App on that repository; removing a database scope fails closed even if a
stale local allowlist still names it.

### Worker drain, revocation, and rotation

Use the authenticated dashboard or the explicit operator task to drain a worker
before maintenance. Draining stops new claims but does not itself erase a
workspace or credential:

```powershell
docker compose @ComposeFiles exec coordinator mix symphony.worker.drain `
  --worker-id WORKER-UUID `
  --actor owner `
  --confirm-drain
```

Resume it only after its active run has reached a durable outcome and its local
state has been reconciled. After rotation, resume additionally requires a
successful exact registration with the current credential generation:

```powershell
docker compose @ComposeFiles exec coordinator mix symphony.worker.resume `
  --worker-id WORKER-UUID `
  --actor owner `
  --confirm-resume
```

A suspected bearer compromise requires immediate containment, but revocation is
`OWNER APPROVAL REQUIRED` for that exact worker. It is a credential/destructive
operation that fences active runs before invalidating the bearer:

```powershell
docker compose @ComposeFiles exec coordinator mix symphony.worker.revoke `
  --worker-id WORKER-UUID `
  --actor owner `
  --confirm-revoke
```

Rotation is an `OWNER APPROVAL REQUIRED` secret update for that exact worker. It
immediately invalidates the old bearer, fences active work, leaves the worker
drained, and prints the replacement exactly once:

```powershell
docker compose @ComposeFiles exec coordinator mix symphony.worker.rotate `
  --worker-id WORKER-UUID `
  --actor owner `
  --confirm-secret-update
```

Store the replacement on the intended machine, restart the worker, verify the
exact provisioned identity/capabilities and heartbeat, reconcile prior work,
then resume it from the dashboard. Audit records contain the generation and
fenced-job counts but never the bearer. Requests authenticated against an older
generation are rejected inside the same database transactions that register,
claim, heartbeat, publish, message, or complete work.

## 8. Backup and restore drill

The production backup destination and retention remain an owner decision. The
minimum proposed policy is encrypted nightly logical backups retained for 14
days, weekly backups retained for eight weeks, one off-host copy, and a monthly
isolated restore test.

`OWNER APPROVAL REQUIRED` to create the backup staging area and temporary
restore container/volume. Set `$BackupRoot` to the approved protected,
sufficiently sized destination, never the repository or Docker `/tmp`. The
following PowerShell flow streams a custom archive directly to a unique host
directory, checks every native-command exit, verifies the archive catalog,
restores first into a network-isolated archive-validation instance and then into
a second clean instance initialized with the production role split. It promotes
the whole staging directory by same-volume rename only after both verifications.

```powershell
$BackupRoot = "D:\protected\symphony-backups" # replace with approved destination
$OperatorPrincipal = "$env:USERDOMAIN\$env:USERNAME"
New-Item -ItemType Directory -Force -Path $BackupRoot -ErrorAction Stop | Out-Null
icacls $BackupRoot /inheritance:r /grant:r `
  "${OperatorPrincipal}:(OI)(CI)F" "SYSTEM:(OI)(CI)F" | Out-Null
if ($LASTEXITCODE -ne 0) { throw "Could not protect backup root ACL" }

$DatabaseBytesText = docker compose @ComposeFiles --profile maintenance run `
  --rm --no-deps backup size
if ($LASTEXITCODE -ne 0) { throw "Could not measure the database" }
[int64]$DatabaseBytes = (($DatabaseBytesText | Out-String).Trim())
$RequiredFreeBytes = [Math]::Max([int64](2GB), [int64]($DatabaseBytes * 2))
$BackupDrive = (Get-Item -LiteralPath $BackupRoot -ErrorAction Stop).PSDrive
if ($BackupDrive.Free -lt $RequiredFreeBytes) {
  throw "Backup destination needs at least $RequiredFreeBytes free bytes"
}

$BackupId = (Get-Date).ToUniversalTime().ToString("yyyyMMddTHHmmssZ") + `
  "-" + [Guid]::NewGuid().ToString("N")
$Staging = Join-Path $BackupRoot ".staging-$BackupId"
$VerifiedRoot = Join-Path $BackupRoot "verified"
$FinalDirectory = Join-Path $VerifiedRoot $BackupId
$ArchiveName = "$BackupId.dump"
$StagedArchive = Join-Path $Staging $ArchiveName
$HashFile = Join-Path $Staging "$ArchiveName.sha256"

if ((Test-Path -LiteralPath $Staging) -or
    (Test-Path -LiteralPath $FinalDirectory)) {
  throw "Unique backup destination already exists"
}
New-Item -ItemType Directory -Path $Staging -ErrorAction Stop | Out-Null
New-Item -ItemType Directory -Force -Path $VerifiedRoot -ErrorAction Stop | Out-Null
icacls $Staging /inheritance:r /grant:r `
  "${OperatorPrincipal}:(OI)(CI)F" "SYSTEM:(OI)(CI)F" | Out-Null
if ($LASTEXITCODE -ne 0) { throw "Could not protect unique staging ACL" }

$MigrationVersionsSql = `
  "SELECT version::text FROM schema_migrations ORDER BY version"
$LatestAuditMarkerSql = @'
SELECT id::text || ':' || md5(row_to_json(marker)::text)
FROM (
  SELECT id, actor, action, target_type, target_id, metadata, occurred_at, inserted_at
  FROM audit_events
  ORDER BY occurred_at DESC, id DESC
  LIMIT 1
) AS marker
'@.Trim()

$SourceMigrationVersions = @(docker compose @ComposeFiles exec -T `
  --env "SYMPHONY_VALIDATION_SQL=$MigrationVersionsSql" postgres sh -eu -c `
  'PGPASSWORD="$(cat "$SYMPHONY_MIGRATION_PASSWORD_FILE")"; export PGPASSWORD; exec psql --host 127.0.0.1 --no-password --username "$SYMPHONY_MIGRATION_ROLE" --dbname "$POSTGRES_DB" --tuples-only --no-align --command="$SYMPHONY_VALIDATION_SQL"' | `
  ForEach-Object { $_.Trim() } | Where-Object { $_ })
if ($LASTEXITCODE -ne 0 -or $SourceMigrationVersions.Count -eq 0 -or
    @($SourceMigrationVersions | Where-Object { $_ -notmatch '^\d+$' }).Count -ne 0) {
  throw "Could not capture the source migration manifest"
}

$SourceAuditMarkerLines = @(docker compose @ComposeFiles exec -T `
  --env "SYMPHONY_VALIDATION_SQL=$LatestAuditMarkerSql" postgres sh -eu -c `
  'PGPASSWORD="$(cat "$SYMPHONY_MIGRATION_PASSWORD_FILE")"; export PGPASSWORD; exec psql --host 127.0.0.1 --no-password --username "$SYMPHONY_MIGRATION_ROLE" --dbname "$POSTGRES_DB" --tuples-only --no-align --command="$SYMPHONY_VALIDATION_SQL"' | `
  ForEach-Object { $_.Trim() } | Where-Object { $_ })
if ($LASTEXITCODE -ne 0 -or $SourceAuditMarkerLines.Count -ne 1 -or
    $SourceAuditMarkerLines[0] -notmatch `
      '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}:[0-9a-f]{32}$') {
  throw "A representative source audit record is required before backup verification"
}
$SourceAuditMarker = $SourceAuditMarkerLines[0]
$SourceAuditId = $SourceAuditMarker.Split(":", 2)[0]
$AuditMarkerSql = @"
SELECT id::text || ':' || md5(row_to_json(marker)::text)
FROM (
  SELECT id, actor, action, target_type, target_id, metadata, occurred_at, inserted_at
  FROM audit_events
  WHERE id = '$SourceAuditId'::uuid
) AS marker
"@.Trim()

docker compose @ComposeFiles --profile maintenance run --rm --no-deps `
  --volume "${Staging}:/backup" backup dump $ArchiveName
if ($LASTEXITCODE -ne 0) { throw "pg_dump failed; staging was not promoted" }
if (-not (Test-Path -LiteralPath $StagedArchive) -or
    (Get-Item -LiteralPath $StagedArchive).Length -le 0) {
  throw "Backup archive is absent or empty; staging was not promoted"
}

docker compose @ComposeFiles --profile maintenance run --rm --no-deps `
  --volume "${Staging}:/backup:ro" archive-validator list $ArchiveName
if ($LASTEXITCODE -ne 0) {
  throw "pg_restore --list rejected the archive; staging was not promoted"
}
$ArchiveHash = (Get-FileHash -LiteralPath $StagedArchive -Algorithm SHA256 `
  -ErrorAction Stop).Hash
if (-not $ArchiveHash) { throw "Could not hash staged archive" }
Set-Content -LiteralPath $HashFile -Value "$ArchiveHash  $ArchiveName" `
  -Encoding ascii -NoNewline -ErrorAction Stop

$RenderedCompose = docker compose @ComposeFiles --profile maintenance config --format json
if ($LASTEXITCODE -ne 0) { throw "Could not resolve the pinned restore image" }
$RestoreDeployment = $RenderedCompose | ConvertFrom-Json -ErrorAction Stop
$RestoreImage = [string]$RestoreDeployment.services.backup.image
$RenderedPostgresEnvironment = $RestoreDeployment.services.postgres.environment
$ProductionAdminRole = [string]$RenderedPostgresEnvironment.POSTGRES_USER
$ProductionMigrationRole = `
  [string]$RenderedPostgresEnvironment.SYMPHONY_MIGRATION_ROLE
$ProductionAppRole = [string]$RenderedPostgresEnvironment.SYMPHONY_APP_ROLE
$ProductionRoles = @(
  $ProductionAdminRole,
  $ProductionMigrationRole,
  $ProductionAppRole
)
if (-not $RestoreImage -or
    @($ProductionRoles | Where-Object { $_ -notmatch '^[a-z_][a-z0-9_]{0,62}$' }).Count -ne 0 -or
    @($ProductionRoles | Select-Object -Unique).Count -ne 3) {
  throw "Rendered restore image or production role identities are invalid"
}
$RestoreSuffix = $BackupId.ToLowerInvariant()
$RestoreContainer = "symphony-restore-$RestoreSuffix"
$RestoreVolume = "symphony_restore_$($RestoreSuffix.Replace('-', '_'))"
$RestoreLabelKey = "local.symphony.restore-id"
$RestoreLabel = "${RestoreLabelKey}=$BackupId"
$RestoreContainerId = $null
$RestoreVolumeCreated = $false
$RestoreContainerCreated = $false
$RestoreVolumeOwned = $false
$RestoreContainerOwned = $false
$RestorePassed = $false
$CleanupPassed = $true

function Get-ExactDockerLabel {
  param([object]$Labels, [string]$Key)
  if ($null -eq $Labels) { return $null }
  $Property = $Labels.PSObject.Properties[$Key]
  if ($null -eq $Property) { return $null }
  return [string]$Property.Value
}

$ExistingContainers = @(docker container ls --all --format '{{.Names}}')
if ($LASTEXITCODE -ne 0) { throw "Could not inspect existing container names" }
if ($ExistingContainers -ccontains $RestoreContainer) {
  throw "Exact restore-container name already exists; it will not be touched"
}
$ExistingVolumes = @(docker volume ls --format '{{.Name}}')
if ($LASTEXITCODE -ne 0) { throw "Could not inspect existing volume names" }
if ($ExistingVolumes -ccontains $RestoreVolume) {
  throw "Exact restore-volume name already exists; it will not be touched"
}

try {
  docker volume create --label $RestoreLabel $RestoreVolume | Out-Null
  if ($LASTEXITCODE -ne 0) { throw "Could not create isolated restore volume" }
  $RestoreVolumeCreated = $true

  $VolumeInspectText = docker volume inspect $RestoreVolume
  if ($LASTEXITCODE -ne 0) { throw "Could not verify isolated restore volume" }
  $VolumeInspect = @(($VolumeInspectText | ConvertFrom-Json -ErrorAction Stop))[0]
  $VolumeLabelValue = Get-ExactDockerLabel $VolumeInspect.Labels $RestoreLabelKey
  if ($VolumeInspect.Name -cne $RestoreVolume -or
      $VolumeLabelValue -cne $BackupId) {
    throw "Restore volume identity/label mismatch; it will not be deleted"
  }
  $RestoreVolumeOwned = $true

  $DataMount = "type=volume,source=$RestoreVolume,target=/var/lib/postgresql/data"
  $ArchiveMount = "type=bind,source=$StagedArchive,target=/restore/$ArchiveName,readonly"
  docker run --detach --network none --name $RestoreContainer --label $RestoreLabel `
    --user 999:999 --read-only --cap-drop ALL `
    --security-opt no-new-privileges=true `
    --cpus 2 --memory 2g --memory-swap 2g --pids-limit 256 `
    --stop-timeout 30 --shm-size 64m `
    --log-driver local --log-opt max-size=10m --log-opt max-file=3 `
    --tmpfs "/tmp:rw,noexec,nosuid,nodev,uid=999,gid=999,size=64m,mode=1777" `
    --tmpfs "/var/run/postgresql:rw,noexec,nosuid,nodev,uid=999,gid=999,size=32m,mode=3775" `
    --mount $DataMount --mount $ArchiveMount `
    --env POSTGRES_HOST_AUTH_METHOD=trust $RestoreImage | Out-Null
  if ($LASTEXITCODE -ne 0) { throw "Could not start isolated restore PostgreSQL" }
  $RestoreContainerCreated = $true

  $ContainerInspectText = docker container inspect $RestoreContainer
  if ($LASTEXITCODE -ne 0) { throw "Could not verify isolated restore container" }
  $ContainerInspect = @(($ContainerInspectText | ConvertFrom-Json -ErrorAction Stop))[0]
  $ContainerLabelValue = Get-ExactDockerLabel $ContainerInspect.Config.Labels $RestoreLabelKey
  if ($ContainerInspect.Name.TrimStart("/") -cne $RestoreContainer -or
      $ContainerLabelValue -cne $BackupId -or
      $ContainerInspect.Config.User -cne "999:999" -or
      -not $ContainerInspect.HostConfig.ReadonlyRootfs -or
      $ContainerInspect.HostConfig.NetworkMode -cne "none") {
    throw "Restore container identity/security mismatch; it will not be deleted"
  }
  $RestoreContainerId = $ContainerInspect.Id
  $RestoreContainerOwned = $true

  $RestoreReady = $false
  for ($Attempt = 1; $Attempt -le 60; $Attempt++) {
    docker exec $RestoreContainer pg_isready --username postgres --dbname postgres *> $null
    if ($LASTEXITCODE -eq 0) { $RestoreReady = $true; break }
    Start-Sleep -Seconds 2
  }
  if (-not $RestoreReady) { throw "Isolated restore PostgreSQL was not ready" }

  $DockerFreeKbText = docker exec $RestoreContainer sh -eu -c `
    "df -Pk /var/lib/postgresql/data | awk 'NR == 2 {print `$4}'"
  if ($LASTEXITCODE -ne 0) { throw "Could not measure isolated restore storage" }
  [int64]$DockerFreeBytes = ([int64](($DockerFreeKbText | Out-String).Trim())) * 1KB
  if ($DockerFreeBytes -lt $RequiredFreeBytes) {
    throw "Docker storage needs at least $RequiredFreeBytes free bytes"
  }

  docker exec $RestoreContainer createdb --username postgres symphony_restore
  if ($LASTEXITCODE -ne 0) { throw "Could not create isolated restore database" }
  docker exec $RestoreContainer pg_restore --exit-on-error --no-owner `
    --no-privileges --username postgres --dbname symphony_restore `
    "/restore/$ArchiveName"
  if ($LASTEXITCODE -ne 0) { throw "Isolated pg_restore failed" }

  $TableCountText = docker exec $RestoreContainer psql --username postgres `
    --dbname symphony_restore --tuples-only --no-align --command `
    "SELECT count(*) FROM information_schema.tables WHERE table_schema = 'public'"
  if ($LASTEXITCODE -ne 0 -or [int](($TableCountText | Out-String).Trim()) -le 0) {
    throw "Isolated restore contains no public tables"
  }
  $RestoredMigrationVersions = @(docker exec `
    --env "SYMPHONY_VALIDATION_SQL=$MigrationVersionsSql" $RestoreContainer `
    psql --username postgres --dbname symphony_restore --tuples-only --no-align `
    --command $MigrationVersionsSql | ForEach-Object { $_.Trim() } | `
    Where-Object { $_ })
  if ($LASTEXITCODE -ne 0 -or
      ($RestoredMigrationVersions -join "`n") -cne
        ($SourceMigrationVersions -join "`n")) {
    throw "Isolated restore migration history does not exactly match the source"
  }
  $SystemStateCountText = docker exec $RestoreContainer psql --username postgres `
    --dbname symphony_restore --tuples-only --no-align --command `
    "SELECT count(*) FROM system_state"
  if ($LASTEXITCODE -ne 0 -or [int](($SystemStateCountText | Out-String).Trim()) -ne 1) {
    throw "Isolated restore does not contain exactly one system_state row"
  }
  $RestoredAuditMarkerLines = @(docker exec `
    --env "SYMPHONY_VALIDATION_SQL=$AuditMarkerSql" $RestoreContainer `
    psql --username postgres --dbname symphony_restore --tuples-only --no-align `
    --command $AuditMarkerSql | ForEach-Object { $_.Trim() } | `
    Where-Object { $_ })
  if ($LASTEXITCODE -ne 0 -or $RestoredAuditMarkerLines.Count -ne 1 -or
      $RestoredAuditMarkerLines[0] -cne $SourceAuditMarker) {
    throw "Representative audit evidence did not survive the isolated restore"
  }
  $RestorePassed = $true
}
finally {
  if ($RestoreContainerCreated) {
    if (-not $RestoreContainerOwned) {
      $CleanupPassed = $false
    } else {
      $CleanupContainerText = docker container inspect $RestoreContainer
      if ($LASTEXITCODE -ne 0) {
        $CleanupPassed = $false
      } else {
        $CleanupContainer = @(($CleanupContainerText | ConvertFrom-Json -ErrorAction Stop))[0]
        $CleanupContainerLabel = Get-ExactDockerLabel `
          $CleanupContainer.Config.Labels $RestoreLabelKey
        if ($CleanupContainer.Id -cne $RestoreContainerId -or
            $CleanupContainer.Name.TrimStart("/") -cne $RestoreContainer -or
            $CleanupContainerLabel -cne $BackupId) {
          $CleanupPassed = $false
        } else {
          docker container rm --force $RestoreContainer | Out-Null
          if ($LASTEXITCODE -ne 0) { $CleanupPassed = $false }
        }
      }
    }
  }
  if ($RestoreVolumeCreated) {
    if (-not $RestoreVolumeOwned) {
      $CleanupPassed = $false
    } else {
      $CleanupVolumeText = docker volume inspect $RestoreVolume
      if ($LASTEXITCODE -ne 0) {
        $CleanupPassed = $false
      } else {
        $CleanupVolume = @(($CleanupVolumeText | ConvertFrom-Json -ErrorAction Stop))[0]
        $CleanupVolumeLabel = Get-ExactDockerLabel `
          $CleanupVolume.Labels $RestoreLabelKey
        if ($CleanupVolume.Name -cne $RestoreVolume -or
            $CleanupVolumeLabel -cne $BackupId) {
          $CleanupPassed = $false
        } else {
          docker volume rm $RestoreVolume | Out-Null
          if ($LASTEXITCODE -ne 0) { $CleanupPassed = $false }
        }
      }
    }
  }
}

if (-not $RestorePassed -or -not $CleanupPassed) {
  throw "Isolated restore verification or cleanup failed; role restore was not started"
}

$RoleRestoreContainer = "symphony-role-restore-$RestoreSuffix"
$RoleRestoreVolume = "symphony_role_restore_$($RestoreSuffix.Replace('-', '_'))"
$RoleRestoreLabelKey = "local.symphony.role-restore-id"
$RoleRestoreLabel = "${RoleRestoreLabelKey}=$BackupId"
$RoleRestoreContainerId = $null
$RoleRestoreVolumeCreated = $false
$RoleRestoreContainerCreated = $false
$RoleRestoreVolumeOwned = $false
$RoleRestoreContainerOwned = $false
$RoleRestorePassed = $false
$RoleCleanupPassed = $true
$RoleRestoreDatabase = "symphony_role_restore"

$ExistingContainers = @(docker container ls --all --format '{{.Names}}')
if ($LASTEXITCODE -ne 0) { throw "Could not inspect existing container names" }
if ($ExistingContainers -ccontains $RoleRestoreContainer) {
  throw "Exact role-restore container name already exists; it will not be touched"
}
$ExistingVolumes = @(docker volume ls --format '{{.Name}}')
if ($LASTEXITCODE -ne 0) { throw "Could not inspect existing volume names" }
if ($ExistingVolumes -ccontains $RoleRestoreVolume) {
  throw "Exact role-restore volume name already exists; it will not be touched"
}

if (-not $env:SYMPHONY_SECRET_DIRECTORY -or
    -not [IO.Path]::IsPathFullyQualified($env:SYMPHONY_SECRET_DIRECTORY)) {
  throw "SYMPHONY_SECRET_DIRECTORY must be an absolute path"
}
$RoleSecretRoot = [IO.Path]::GetFullPath($env:SYMPHONY_SECRET_DIRECTORY)
$RoleAdminSecretPath = Join-Path $RoleSecretRoot "postgres_admin_password"
$RoleMigrationSecretPath = Join-Path $RoleSecretRoot "postgres_migration_password"
$RoleAppSecretPath = Join-Path $RoleSecretRoot "postgres_app_password"
$InitRolesScript = (Resolve-Path -LiteralPath `
  "docker\postgres-init-roles.sh" -ErrorAction Stop).Path
foreach ($RequiredPath in @(
    $RoleAdminSecretPath,
    $RoleMigrationSecretPath,
    $RoleAppSecretPath,
    $InitRolesScript
  )) {
  if (-not (Test-Path -LiteralPath $RequiredPath -PathType Leaf)) {
    throw "Required role-restore input is absent"
  }
}

try {
  docker volume create --label $RoleRestoreLabel $RoleRestoreVolume | Out-Null
  if ($LASTEXITCODE -ne 0) { throw "Could not create role-restore volume" }
  $RoleRestoreVolumeCreated = $true

  $RoleVolumeInspectText = docker volume inspect $RoleRestoreVolume
  if ($LASTEXITCODE -ne 0) { throw "Could not verify role-restore volume" }
  $RoleVolumeInspect = @(($RoleVolumeInspectText | ConvertFrom-Json -ErrorAction Stop))[0]
  $RoleVolumeLabelValue = Get-ExactDockerLabel `
    $RoleVolumeInspect.Labels $RoleRestoreLabelKey
  if ($RoleVolumeInspect.Name -cne $RoleRestoreVolume -or
      $RoleVolumeLabelValue -cne $BackupId) {
    throw "Role-restore volume identity/label mismatch; it will not be deleted"
  }
  $RoleRestoreVolumeOwned = $true

  $RoleDataMount = `
    "type=volume,source=$RoleRestoreVolume,target=/var/lib/postgresql/data"
  $RoleArchiveMount = `
    "type=bind,source=$StagedArchive,target=/restore/$ArchiveName,readonly"
  $RoleInitMount = `
    "type=bind,source=$InitRolesScript,target=/docker-entrypoint-initdb.d/10-symphony-roles.sh,readonly"
  $RoleAdminMount = `
    "type=bind,source=$RoleAdminSecretPath,target=/run/role-secrets/postgres_admin_password,readonly"
  $RoleMigrationMount = `
    "type=bind,source=$RoleMigrationSecretPath,target=/run/role-secrets/postgres_migration_password,readonly"
  $RoleAppMount = `
    "type=bind,source=$RoleAppSecretPath,target=/run/role-secrets/postgres_app_password,readonly"

  docker run --detach --network none --name $RoleRestoreContainer `
    --label $RoleRestoreLabel --user 999:999 --read-only --cap-drop ALL `
    --security-opt no-new-privileges=true `
    --cpus 2 --memory 2g --memory-swap 2g --pids-limit 256 `
    --stop-timeout 30 --shm-size 64m `
    --log-driver local --log-opt max-size=10m --log-opt max-file=3 `
    --tmpfs "/tmp:rw,noexec,nosuid,nodev,uid=999,gid=999,size=64m,mode=1777" `
    --tmpfs "/var/run/postgresql:rw,noexec,nosuid,nodev,uid=999,gid=999,size=32m,mode=3775" `
    --mount $RoleDataMount --mount $RoleArchiveMount --mount $RoleInitMount `
    --mount $RoleAdminMount --mount $RoleMigrationMount --mount $RoleAppMount `
    --env "POSTGRES_DB=$RoleRestoreDatabase" `
    --env "POSTGRES_USER=$ProductionAdminRole" `
    --env POSTGRES_PASSWORD_FILE=/run/role-secrets/postgres_admin_password `
    --env "SYMPHONY_MIGRATION_ROLE=$ProductionMigrationRole" `
    --env SYMPHONY_MIGRATION_PASSWORD_FILE=/run/role-secrets/postgres_migration_password `
    --env "SYMPHONY_APP_ROLE=$ProductionAppRole" `
    --env SYMPHONY_APP_PASSWORD_FILE=/run/role-secrets/postgres_app_password `
    --env "SYMPHONY_RESTORE_ARCHIVE=/restore/$ArchiveName" `
    $RestoreImage | Out-Null
  if ($LASTEXITCODE -ne 0) { throw "Could not start role-split restore PostgreSQL" }
  $RoleRestoreContainerCreated = $true

  $RoleContainerInspectText = docker container inspect $RoleRestoreContainer
  if ($LASTEXITCODE -ne 0) { throw "Could not verify role-restore container" }
  $RoleContainerInspect = `
    @(($RoleContainerInspectText | ConvertFrom-Json -ErrorAction Stop))[0]
  $RoleContainerLabelValue = Get-ExactDockerLabel `
    $RoleContainerInspect.Config.Labels $RoleRestoreLabelKey
  if ($RoleContainerInspect.Name.TrimStart("/") -cne $RoleRestoreContainer -or
      $RoleContainerLabelValue -cne $BackupId -or
      $RoleContainerInspect.Config.User -cne "999:999" -or
      -not $RoleContainerInspect.HostConfig.ReadonlyRootfs -or
      $RoleContainerInspect.HostConfig.NetworkMode -cne "none") {
    throw "Role-restore container identity/security mismatch; it will not be deleted"
  }
  $RoleRestoreContainerId = $RoleContainerInspect.Id
  $RoleRestoreContainerOwned = $true

  $RoleRestoreReady = $false
  for ($Attempt = 1; $Attempt -le 60; $Attempt++) {
    docker exec $RoleRestoreContainer pg_isready --host 127.0.0.1 `
      --username $ProductionMigrationRole --dbname $RoleRestoreDatabase *> $null
    if ($LASTEXITCODE -eq 0) { $RoleRestoreReady = $true; break }
    Start-Sleep -Seconds 2
  }
  if (-not $RoleRestoreReady) { throw "Role-split restore PostgreSQL was not ready" }

  docker exec $RoleRestoreContainer sh -eu -c `
    'PGPASSWORD="$(cat /run/role-secrets/postgres_migration_password)"; export PGPASSWORD; exec pg_restore --host 127.0.0.1 --no-password --exit-on-error --no-owner --no-privileges --username "$SYMPHONY_MIGRATION_ROLE" --dbname "$POSTGRES_DB" "$SYMPHONY_RESTORE_ARCHIVE"'
  if ($LASTEXITCODE -ne 0) {
    throw "Production-role pg_restore failed as the non-superuser migrator"
  }

  # pg_restore creates tables after first-boot role initialization. The
  # migrator's default privileges therefore grant runtime DML on every restored
  # table, including Ecto's ledger, and the already-restored hardening migration
  # does not run again. Revoke the ledger grant explicitly. The role came from
  # rendered Compose and passed the strict identifier check above; psql's
  # :"app_role" form still performs identifier quoting rather than SQL string
  # interpolation.
  docker exec $RoleRestoreContainer sh -eu -c `
    'PGPASSWORD="$(cat /run/role-secrets/postgres_migration_password)"; export PGPASSWORD; exec psql --host 127.0.0.1 --no-password --username "$SYMPHONY_MIGRATION_ROLE" --dbname "$POSTGRES_DB" --set=app_role="$SYMPHONY_APP_ROLE" --command="REVOKE ALL PRIVILEGES ON TABLE public.schema_migrations FROM PUBLIC, :\"app_role\""'
  if ($LASTEXITCODE -ne 0) {
    throw "Could not revoke runtime privileges on the restored migration ledger"
  }

  $RoleMigrationVersions = @(docker exec `
    --env "SYMPHONY_VALIDATION_SQL=$MigrationVersionsSql" `
    $RoleRestoreContainer sh -eu -c `
    'PGPASSWORD="$(cat /run/role-secrets/postgres_migration_password)"; export PGPASSWORD; exec psql --host 127.0.0.1 --no-password --username "$SYMPHONY_MIGRATION_ROLE" --dbname "$POSTGRES_DB" --tuples-only --no-align --command="$SYMPHONY_VALIDATION_SQL"' | `
    ForEach-Object { $_.Trim() } | Where-Object { $_ })
  if ($LASTEXITCODE -ne 0 -or
      ($RoleMigrationVersions -join "`n") -cne
        ($SourceMigrationVersions -join "`n")) {
    throw "Role-split restore migration history does not exactly match the source"
  }

  $SchemaMigrationsPrivilegesSql = @"
SELECT string_agg(privilege, ',' ORDER BY privilege)
FROM unnest(ARRAY[
  'SELECT', 'INSERT', 'UPDATE', 'DELETE', 'TRUNCATE',
  'REFERENCES', 'TRIGGER', 'MAINTAIN'
]::text[]) AS privilege
WHERE has_table_privilege(
  current_user,
  'public.schema_migrations',
  privilege
)
"@.Trim()
  $UnexpectedSchemaMigrationsPrivileges = docker exec `
    --env "SYMPHONY_VALIDATION_SQL=$SchemaMigrationsPrivilegesSql" `
    $RoleRestoreContainer sh -eu -c `
    'PGPASSWORD="$(cat /run/role-secrets/postgres_app_password)"; export PGPASSWORD; exec psql --host 127.0.0.1 --no-password --username "$SYMPHONY_APP_ROLE" --dbname "$POSTGRES_DB" --tuples-only --no-align --command="$SYMPHONY_VALIDATION_SQL"'
  if ($LASTEXITCODE -ne 0 -or
      ($UnexpectedSchemaMigrationsPrivileges | Out-String).Trim() -cne "") {
    throw "Application role retains a privilege on public.schema_migrations"
  }

  $RoleAuditMarkerLines = @(docker exec `
    --env "SYMPHONY_VALIDATION_SQL=$AuditMarkerSql" `
    $RoleRestoreContainer sh -eu -c `
    'PGPASSWORD="$(cat /run/role-secrets/postgres_app_password)"; export PGPASSWORD; exec psql --host 127.0.0.1 --no-password --username "$SYMPHONY_APP_ROLE" --dbname "$POSTGRES_DB" --tuples-only --no-align --command="$SYMPHONY_VALIDATION_SQL"' | `
    ForEach-Object { $_.Trim() } | Where-Object { $_ })
  if ($LASTEXITCODE -ne 0 -or $RoleAuditMarkerLines.Count -ne 1 -or
      $RoleAuditMarkerLines[0] -cne $SourceAuditMarker) {
    throw "Representative audit evidence did not survive the role-split restore"
  }

  $RoleSystemStateCountText = docker exec $RoleRestoreContainer sh -eu -c `
    'PGPASSWORD="$(cat /run/role-secrets/postgres_app_password)"; export PGPASSWORD; exec psql --host 127.0.0.1 --no-password --username "$SYMPHONY_APP_ROLE" --dbname "$POSTGRES_DB" --tuples-only --no-align --command="SELECT count(*) FROM system_state"'
  if ($LASTEXITCODE -ne 0 -or
      [int](($RoleSystemStateCountText | Out-String).Trim()) -ne 1) {
    throw "Role-split restore does not contain exactly one system_state row"
  }

  $UnexpectedOwnerCountText = docker exec `
    --env 'SYMPHONY_VALIDATION_SQL=SELECT count(*) FROM pg_class AS object JOIN pg_namespace AS namespace ON namespace.oid = object.relnamespace WHERE namespace.nspname = ''public'' AND object.relkind IN (''r'', ''p'', ''S'', ''v'', ''m'', ''f'') AND pg_get_userbyid(object.relowner) <> current_user' `
    $RoleRestoreContainer sh -eu -c `
    'PGPASSWORD="$(cat /run/role-secrets/postgres_migration_password)"; export PGPASSWORD; exec psql --host 127.0.0.1 --no-password --username "$SYMPHONY_MIGRATION_ROLE" --dbname "$POSTGRES_DB" --tuples-only --no-align --command="$SYMPHONY_VALIDATION_SQL"'
  if ($LASTEXITCODE -ne 0 -or
      [int](($UnexpectedOwnerCountText | Out-String).Trim()) -ne 0) {
    throw "Restored public objects are not all owned by the migration role"
  }

  $AppDmlProbeId = [Guid]::NewGuid().ToString()
  $AppDmlProbeSlug = "restore-dml-$($AppDmlProbeId.Replace('-', ''))"
  $AppDmlSql = @"
BEGIN;
SELECT count(*) FROM projects;
INSERT INTO projects
  (id, name, slug, settings, inserted_at, updated_at)
VALUES
  ('$AppDmlProbeId'::uuid, 'Restore DML probe', '$AppDmlProbeSlug', '{}'::jsonb,
   CURRENT_TIMESTAMP, CURRENT_TIMESTAMP);
UPDATE projects
SET name = 'Restore DML probe updated', updated_at = CURRENT_TIMESTAMP
WHERE id = '$AppDmlProbeId'::uuid;
DELETE FROM projects WHERE id = '$AppDmlProbeId'::uuid;
ROLLBACK;
"@.Trim()
  docker exec --env "SYMPHONY_VALIDATION_SQL=$AppDmlSql" `
    $RoleRestoreContainer sh -eu -c `
    'PGPASSWORD="$(cat /run/role-secrets/postgres_app_password)"; export PGPASSWORD; exec psql --host 127.0.0.1 --no-password --username "$SYMPHONY_APP_ROLE" --dbname "$POSTGRES_DB" --set ON_ERROR_STOP=1 --command="$SYMPHONY_VALIDATION_SQL"'
  if ($LASTEXITCODE -ne 0) {
    throw "Application-role representative DML/type checks failed"
  }

  $AuditMutationProbes = @(
    @{
      Name = "UPDATE"
      Sql = "UPDATE public.audit_events SET actor = actor WHERE id = '$SourceAuditId'::uuid"
      ExpectedError = "audit_events is append-only"
    },
    @{
      Name = "DELETE"
      Sql = "DELETE FROM public.audit_events WHERE id = '$SourceAuditId'::uuid"
      ExpectedError = "audit_events is append-only"
    },
    @{
      Name = "TRUNCATE"
      Sql = "TRUNCATE TABLE public.audit_events"
      ExpectedError = "audit_events is append-only|permission denied for table audit_events"
    }
  )
  foreach ($AuditMutationProbe in $AuditMutationProbes) {
    $AuditMutationFailureText = docker exec `
      --env "SYMPHONY_VALIDATION_SQL=$($AuditMutationProbe.Sql)" `
      $RoleRestoreContainer sh -eu -c `
      'PGPASSWORD="$(cat /run/role-secrets/postgres_app_password)"; export PGPASSWORD; exec psql --host 127.0.0.1 --no-password --username "$SYMPHONY_APP_ROLE" --dbname "$POSTGRES_DB" --set ON_ERROR_STOP=1 --command="$SYMPHONY_VALIDATION_SQL"' 2>&1
    $AuditMutationExitCode = $LASTEXITCODE
    if ($AuditMutationExitCode -eq 0 -or
        ($AuditMutationFailureText | Out-String) -notmatch
          $AuditMutationProbe.ExpectedError) {
      throw "Application role audit $($AuditMutationProbe.Name) was not rejected as expected"
    }
  }

  $AuditMarkerAfterMutationLines = @(docker exec `
    --env "SYMPHONY_VALIDATION_SQL=$AuditMarkerSql" `
    $RoleRestoreContainer sh -eu -c `
    'PGPASSWORD="$(cat /run/role-secrets/postgres_app_password)"; export PGPASSWORD; exec psql --host 127.0.0.1 --no-password --username "$SYMPHONY_APP_ROLE" --dbname "$POSTGRES_DB" --tuples-only --no-align --command="$SYMPHONY_VALIDATION_SQL"' | `
    ForEach-Object { $_.Trim() } | Where-Object { $_ })
  if ($LASTEXITCODE -ne 0 -or
      $AuditMarkerAfterMutationLines.Count -ne 1 -or
      $AuditMarkerAfterMutationLines[0] -cne $SourceAuditMarker) {
    throw "Denied audit mutations changed representative append-only evidence"
  }

  $AppCreatePrivilegeText = docker exec $RoleRestoreContainer sh -eu -c `
    'PGPASSWORD="$(cat /run/role-secrets/postgres_app_password)"; export PGPASSWORD; exec psql --host 127.0.0.1 --no-password --username "$SYMPHONY_APP_ROLE" --dbname "$POSTGRES_DB" --tuples-only --no-align --command="SELECT has_schema_privilege(current_user, ''public'', ''CREATE'')"'
  if ($LASTEXITCODE -ne 0 -or
      ($AppCreatePrivilegeText | Out-String).Trim() -cne "f") {
    throw "Application role unexpectedly has public-schema CREATE privilege"
  }

  $DdlProbeName = "symphony_app_ddl_probe_$([Guid]::NewGuid().ToString('N'))"
  $DdlProbeStateSql = `
    "SELECT to_regclass('public.$DdlProbeName') IS NULL"
  $DdlProbeBeforeText = docker exec `
    --env "SYMPHONY_VALIDATION_SQL=$DdlProbeStateSql" `
    $RoleRestoreContainer sh -eu -c `
    'PGPASSWORD="$(cat /run/role-secrets/postgres_app_password)"; export PGPASSWORD; exec psql --host 127.0.0.1 --no-password --username "$SYMPHONY_APP_ROLE" --dbname "$POSTGRES_DB" --tuples-only --no-align --command="$SYMPHONY_VALIDATION_SQL"'
  if ($LASTEXITCODE -ne 0 -or
      ($DdlProbeBeforeText | Out-String).Trim() -cne "t") {
    throw "Application DDL probe name is not initially absent"
  }
  $DdlProbeCreateSql = "CREATE TABLE public.$DdlProbeName (id integer)"
  $AppDdlFailureText = docker exec `
    --env "SYMPHONY_VALIDATION_SQL=$DdlProbeCreateSql" `
    $RoleRestoreContainer sh -eu -c `
    'PGPASSWORD="$(cat /run/role-secrets/postgres_app_password)"; export PGPASSWORD; exec psql --host 127.0.0.1 --no-password --username "$SYMPHONY_APP_ROLE" --dbname "$POSTGRES_DB" --set ON_ERROR_STOP=1 --command="$SYMPHONY_VALIDATION_SQL"' 2>&1
  $AppDdlExitCode = $LASTEXITCODE
  if ($AppDdlExitCode -eq 0) {
    throw "Application role unexpectedly created a table"
  }
  $DdlProbeAfterText = docker exec `
    --env "SYMPHONY_VALIDATION_SQL=$DdlProbeStateSql" `
    $RoleRestoreContainer sh -eu -c `
    'PGPASSWORD="$(cat /run/role-secrets/postgres_app_password)"; export PGPASSWORD; exec psql --host 127.0.0.1 --no-password --username "$SYMPHONY_APP_ROLE" --dbname "$POSTGRES_DB" --tuples-only --no-align --command="$SYMPHONY_VALIDATION_SQL"'
  if ($LASTEXITCODE -ne 0 -or
      ($DdlProbeAfterText | Out-String).Trim() -cne "t") {
    throw "Denied application DDL left an unexpected object"
  }

  $RoleRestorePassed = $true
}
finally {
  if ($RoleRestoreContainerCreated) {
    if (-not $RoleRestoreContainerOwned) {
      $RoleCleanupPassed = $false
    } else {
      $RoleCleanupContainerText = docker container inspect $RoleRestoreContainer
      if ($LASTEXITCODE -ne 0) {
        $RoleCleanupPassed = $false
      } else {
        $RoleCleanupContainer = `
          @(($RoleCleanupContainerText | ConvertFrom-Json -ErrorAction Stop))[0]
        $RoleCleanupContainerLabel = Get-ExactDockerLabel `
          $RoleCleanupContainer.Config.Labels $RoleRestoreLabelKey
        if ($RoleCleanupContainer.Id -cne $RoleRestoreContainerId -or
            $RoleCleanupContainer.Name.TrimStart("/") -cne $RoleRestoreContainer -or
            $RoleCleanupContainerLabel -cne $BackupId) {
          $RoleCleanupPassed = $false
        } else {
          docker container rm --force $RoleRestoreContainer | Out-Null
          if ($LASTEXITCODE -ne 0) { $RoleCleanupPassed = $false }
        }
      }
    }
  }
  if ($RoleRestoreVolumeCreated) {
    if (-not $RoleRestoreVolumeOwned) {
      $RoleCleanupPassed = $false
    } else {
      $RoleCleanupVolumeText = docker volume inspect $RoleRestoreVolume
      if ($LASTEXITCODE -ne 0) {
        $RoleCleanupPassed = $false
      } else {
        $RoleCleanupVolume = `
          @(($RoleCleanupVolumeText | ConvertFrom-Json -ErrorAction Stop))[0]
        $RoleCleanupVolumeLabel = Get-ExactDockerLabel `
          $RoleCleanupVolume.Labels $RoleRestoreLabelKey
        if ($RoleCleanupVolume.Name -cne $RoleRestoreVolume -or
            $RoleCleanupVolumeLabel -cne $BackupId) {
          $RoleCleanupPassed = $false
        } else {
          docker volume rm $RoleRestoreVolume | Out-Null
          if ($LASTEXITCODE -ne 0) { $RoleCleanupPassed = $false }
        }
      }
    }
  }
}

if (-not $RoleRestorePassed -or -not $RoleCleanupPassed) {
  throw "Role-split restore verification or cleanup failed; staging was not promoted"
}
if (Test-Path -LiteralPath $FinalDirectory) {
  throw "Refusing to overwrite an existing verified backup"
}
Move-Item -LiteralPath $Staging -Destination $FinalDirectory -ErrorAction Stop
Write-Host "Verified backup promoted to $FinalDirectory"
```

The procedure first proves each exact generated container and volume name is
absent. It labels every created object with the unpredictable backup ID, verifies
the name and label immediately after creation, and verifies ID/name/label again
before cleanup. A pre-existing name collision or any identity mismatch is never
deleted. Both restore containers are nonroot, read-only, capability-free,
no-new-privileges, resource/PID/log bounded, have only bounded tmpfs paths, use
`--network none`, and publish no port. The first receives only the staged
archive. The role-split restore additionally receives the reviewed role-init
script and only the three PostgreSQL password files; it receives no GitHub,
Linear, Slack, operator, or session secret. It restores with `--no-owner` and
`--no-privileges` using the production role identities from the rendered
deployment, then proves exact migration and representative audit evidence
through the application role, rolled-back DML on a mutable table, explicit
denial of audit UPDATE/DELETE/TRUNCATE with unchanged evidence, denied
application DDL, and migration-role object ownership.

The same-volume directory rename is the promotion boundary: any dump, catalog,
restore, verification, or cleanup failure leaves every prior directory under
`verified` untouched. Treat a leftover `.staging-*` directory or labeled Docker
object as quarantined sensitive state; inspect it and obtain separate approval
before exact-name cleanup. On Windows, never construct a recursive filesystem
delete from these variables and never delete a path discovered by enumeration.
The role-restore volume contains PostgreSQL password verifiers and must also be
treated as credential-sensitive if its identity-verified cleanup fails.
Move/encrypt the verified directory with the approved off-host backup system and
record its identifier/hash. The repository ignore list is not a security
boundary.

On Proxmox, create the unique staging directory on a filesystem with enough free
space and grant UID/GID `999:999` traverse/write access before the `backup`
container runs; keep all other users out. Restore testing must remain isolated.
Restoring over the active database, deleting backups/staging, or removing the
production PostgreSQL volume is destructive and requires explicit owner
approval. A production restore is not considered complete until schema counts,
dashboard behavior, and representative audit/outbox records have been verified.

### Mandatory offline restore fencing

Every restore and Windows-to-Proxmox database move uses this sequence. Let `N`
be the `fencing_epoch` stored in the database being restored:

PostgreSQL advisory locks are local to one database primary. They cannot fence
two independently reachable primaries. Before exposing a restored or cloned
replacement through its TLS proxy, network-fence the old PostgreSQL endpoint
and old coordinator, then prove from every coordinator and worker network
(including LAN and VPN paths) that neither old endpoint is reachable. Keep the
old deployment powered off or blocked by an independently verified firewall
rule. If that proof is missing, stop: the old and replacement deployments can
both dispatch work and create split-brain even though each holds its own
advisory lock.

1. Stop the old coordinator and confirm it is not running. Fence its PostgreSQL
   endpoint and coordinator ingress as described above. Leave PostgreSQL
   running only where the approved restore procedure requires it, and never on
   a path reachable by the replacement coordinator or any worker.
2. Before any restored coordinator start, set
   `SYMPHONY_EXPECTED_FENCING_EPOCH` in deployment configuration to `N + 1`.
   This deliberate mismatch keeps a restored epoch-`N` database from starting.
3. Perform the separately approved restore while the coordinator remains
   stopped. Do not use `docker compose @ComposeFiles up coordinator` yet.
4. Run status, enter recovery at epoch `N`, then bump it. The commands acquire a
   PostgreSQL advisory lock and refuse if a live coordinator still owns it:

   `OWNER APPROVAL REQUIRED`: `enter` mutates recovery state and `bump_epoch`
   invalidates all prior worker bearers, job leases, and processing outbox
   claims. Approval for the restore itself does not silently authorize this
   separate credential/destructive operation.

```powershell
docker compose @ComposeFiles stop coordinator
if ($LASTEXITCODE -ne 0) { throw "Coordinator stop failed" }
$RunningCoordinator = docker compose @ComposeFiles ps --quiet --status running coordinator
if ($LASTEXITCODE -ne 0 -or $RunningCoordinator) {
  throw "Coordinator must be confirmed stopped for recovery"
}
docker compose @ComposeFiles --profile maintenance run --rm --no-deps maintenance `
  mix symphony.recovery.status
if ($LASTEXITCODE -ne 0) { throw "Recovery status failed" }
docker compose @ComposeFiles --profile maintenance run --rm --no-deps maintenance `
  mix symphony.recovery.enter `
  --expected-epoch N `
  --actor owner:restore `
  --confirm-control-plane-stopped `
  --confirm-enter-maintenance
if ($LASTEXITCODE -ne 0) { throw "Recovery enter failed" }
docker compose @ComposeFiles --profile maintenance run --rm --no-deps maintenance `
  mix symphony.recovery.bump_epoch `
  --expected-epoch N `
  --actor owner:restore `
  --confirm-control-plane-stopped `
  --confirm-invalidate-workers
if ($LASTEXITCODE -ne 0) { throw "Fencing epoch bump failed" }
docker compose @ComposeFiles --profile maintenance run --rm --no-deps maintenance `
  mix symphony.recovery.status
if ($LASTEXITCODE -ne 0) { throw "Recovery status failed" }
```

If the restored snapshot was already in recovery, `recovery.enter` reports
`recovery_already_in_progress`; do not reset the row. Inspect status and still
bump from its current epoch. After the bump, status must show epoch `N + 1`,
maintenance true, provider writes disabled, recovery required, and counts for
stale worker credentials, running job leases, and processing outbox claims.

5. Reconcile the restored database against read-only GitHub and Linear state,
   especially every active branch/PR and every processing outbox delivery whose
   remote result may be ambiguous. Review active jobs and approvals. Do not
   replay an unknown provider side effect.
6. `OWNER APPROVAL REQUIRED` both to resume (which atomically enables provider
   writes) and to start the restored deployment. Run the first command only
   after reconciliation. Run the second only when the approval explicitly
   covers deployment start; otherwise stop after `resume` and request it:

```powershell
docker compose @ComposeFiles --profile maintenance run --rm --no-deps maintenance `
  mix symphony.recovery.resume `
  --expected-epoch N_PLUS_1 `
  --actor owner:restore `
  --confirm-control-plane-stopped `
  --confirm-provider-state-reconciled `
  --confirm-enable-provider-writes
if ($LASTEXITCODE -ne 0) { throw "Recovery resume failed" }
docker compose @ComposeFiles up --detach --wait --wait-timeout 120 coordinator
if ($LASTEXITCODE -ne 0) { throw "Restored coordinator did not become healthy" }
```

7. Every pre-bump worker bearer remains invalid. With separate owner approval
   for each secret update, rotate the worker bearer, install it on the intended
   machine, register the exact worker identity, reconcile its preserved
   workspace, and only then remove its drain.

PostgreSQL cannot infer that an operator silently attached an old snapshot. The
required rollback interlock is step 2: advance the deployment's expected epoch
before the restored coordinator can start. Skipping that declaration defeats
restore detection and is not an approved recovery workflow.

## 9. Incident checks

- **Worker repeatedly loses a lease:** stop the worker, preserve its workspace,
  compare its branch and commit with GitHub, then inspect run and audit events.
- **GitHub token/scoping failure:** keep the job stopped; verify the persisted
  numeric repository ID, App installation selection, and granted permissions.
- **Linear outage:** no new eligibility decision should be made; completed local
  work remains pending provider reconciliation.
- **Slack outage:** engineering state must be unchanged; inspect failed outbox
  deliveries in the dashboard.
- **Unknown external side effect:** fail closed. Do not retry a merge,
  deployment, destructive action, or secret operation from incomplete evidence.
- **Suspected credential disclosure:** drain affected workers and stop provider
  mutations. Credential rotation is a secret update and requires owner approval
  before execution.

## 10. Pre-Proxmox handoff

Before moving the coordinator:

- drain all workers;
- prove a fresh backup can be restored;
- network-fence the old PostgreSQL endpoint and old coordinator, and prove from
  every coordinator/worker LAN and VPN path that both are unreachable before
  exposing the restored or cloned Proxmox replacement; advisory locks are
  database-primary-local and do not prevent cross-primary split-brain;
- preserve or deliberately migrate the HTTPS DNS name;
- transfer secrets through the approved secret store, not through Git;
- advance `SYMPHONY_EXPECTED_FENCING_EPOCH`, enter offline recovery, and bump the
  PostgreSQL global fencing epoch before starting the Proxmox coordinator;
- reconcile every active GitHub branch, pull request, Linear item, and outbox
  delivery before dispatch resumes.

RAID, Docker volumes, VM snapshots, and GitHub source history do not replace an
application-consistent PostgreSQL backup.
