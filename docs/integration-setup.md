# Coordinator integration setup

This document defines the least-privilege identities expected by the local
control plane. It contains no real identifiers or credentials.

Creating, replacing, or storing any private key, API key, webhook URL, worker
bearer credential, or database/operator password requires the owner's explicit
approval for that specific secret change.

## GitHub App

Create one GitHub App dedicated to this coordinator. Install it with **selected
repositories only** and initially select only the RoutePlanner pilot repository.
Do not use a personal access token for automated workers.

Repository permissions required by the implemented boundaries are:

| Permission | Access | Use |
| --- | --- | --- |
| Metadata | Read | GitHub's implicit repository identity access |
| Contents | Read and write | Resolve trusted refs and push assigned `codex/*` branches |
| Pull requests | Read and write | Create/reconcile one draft PR and read review state |
| Checks | Read | Read check-run conclusions for the verified PR head |
| Commit statuses | Read | Read legacy/status-context conclusions for the verified PR head |

Do not grant Administration, Actions write, Workflows write, Deployments,
Environments, Secrets, Variables, Members, or repository-hook administration.
The coordinator client intentionally implements no merge, branch-protection,
workflow, deployment, secret, or arbitrary REST operation.

The installation token request names exactly one immutable numeric GitHub
repository ID and requests only the permissions required for that operation.
The response is rejected unless GitHub returns selected-repository scope, the
same repository ID and full name, and no unexpected permission beyond implicit
metadata read. Workers receive only short-lived contents tokens:

- fetch: `contents: read`
- push and remote-head verification: `contents: write`

The App private key never enters PostgreSQL, a worker assignment, a Codex
environment, or a repository workspace. Docker Desktop and Proxmox both use the
file-backed Compose secret mounted only into the coordinator at
`/run/secrets/github_app_private_key`; direct environment injection is not a
supported deployment path.

Draft pull-request creation and update require the assigned branch to resolve
to the exact completed commit SHA immediately before the mutation. Updating an
existing draft also requires a fresh full pull-request identity read, and the
mutation response is verified again. GitHub offers no conditional PR mutation
that atomically locks the branch ref, so this narrows but cannot eliminate a
provider-side ref race. Keep one fenced writer per assigned `codex/*` branch,
disallow force publication, and send any post-check mismatch to owner-reviewed
reconciliation rather than retrying work blindly.

Record these non-secret values for provisioning:

- App ID
- Installation ID
- exact `owner/repository`
- positive numeric repository ID
- default branch

Before unattended work, configure a GitHub ruleset or branch protection for the
default branch that requires a pull request and blocks force pushes and branch
deletion. Required checks are effective only after the repository has at least
one CI workflow or external check producer.

Treat every pull-request workflow, build script, dependency hook, and test as
untrusted code. The pilot's required check must run on a GitHub-hosted runner or
an equivalently disposable isolated runner with a read-only `GITHUB_TOKEN`, no
repository, organization, deployment, signing, or package-publishing secrets,
and no privileged route to the home LAN/VPN. Do not use a persistent self-hosted
runner that also operates the coordinator, a development workstation, or the
ham-radio station. Audit every `pull_request_target` trigger and reusable
workflow before enabling it; untrusted pull-request code must never execute in
a privileged target-branch context. These are deployment gates even though the
GitHub App itself has no Actions or Workflows write permission. See GitHub's
[secure use reference](https://docs.github.com/en/actions/reference/security/secure-use)
and [GitHub App permission guidance](https://docs.github.com/en/apps/creating-github-apps/registering-a-github-app/choosing-permissions-for-a-github-app#choosing-permissions-for-git-access).

## Linear

Use a coordinator-only Linear API key. It is read by the fixed inbound polling
client and the fixed comment mutation client; it is never passed to workers or
Codex.

Choose and record:

- project slug;
- one or more explicit eligible state names;
- optional eligibility label such as `codex`;
- terminal states;
- repository-routing labels for future `ios` and `android` work;
- required capability labels.

Start with one scratch issue. Keep polling disabled until the project and
repository are provisioned, then enable only the smallest state/label gate. The
coordinator will not infer merge, deployment, destructive, or secret operations
from issue text, labels, relations, or comments.

Do not place credentials in a Linear title, description, state, label, blocker,
or attachment-derived snapshot. Secret-looking scalar or JSON content is
rejected before PostgreSQL persistence and must be removed from Linear before
that item can synchronize.

The current implementation uses bounded polling as both inbound synchronization
and repair. GitHub/Linear webhook ingress is not required for the first pilot;
if it is added later, signature verification and event deduplication are a
separate acceptance gate.

## Slack

Create one incoming webhook scoped to the chosen private operational channel.
Slack is outbound-only. The implemented coordinator does not accept slash
commands, interactive buttons, reactions, messages, or approvals from Slack.

The webhook URL is a secret. Docker Desktop and Proxmox both mount it from the
approved file-backed Compose secret; direct environment injection is not a
supported deployment path. Notifications link to the authenticated dashboard
and provider object, but Slack delivery never
changes the engineering job result. Webhook delivery is advisory and
at-least-once. Each payload includes the stable outbox delivery ID, so a retry
after an ambiguous Slack success is recognizable and never constitutes a second
control-plane action.

## Dashboard and network identity

Loopback-only Docker Desktop evaluation may use HTTP. Compose always publishes
the raw application port only on `127.0.0.1`; it cannot be configured as a
direct LAN/VPN bind. Any worker or dashboard connection over the LAN or pfSense
IPSec VPN requires a same-host TLS reverse proxy, an HTTPS hostname, and a
certificate trusted by every participating machine. VPN membership is not an
application identity.

Set these values as one consistent origin:

- `SYMPHONY_PUBLIC_URL`
- `SYMPHONY_CHECK_ORIGINS`
- `SYMPHONY_COORDINATOR_URL` on every remote worker

Set `SYMPHONY_COOKIE_SECURE=true` when HTTPS is enabled. Keep the raw coordinator
port loopback-only. Publish only the same-host reverse proxy's HTTPS port to the
specific approved LAN/VPN interface, restrict it with host and pfSense
firewalls, and never publish either listener on a WAN interface.

The disabled-by-default deployment option, owner-approval gates, and exact
preflight/activation checks are in the
[same-host HTTPS ingress guide](remote-tls-ingress.md).

## Rotation and revocation

Credential rotation is an owner-approved secret update. For provider
credentials, drain workers and stop new Linear eligibility, replace one identity
at a time, run its read-only connection test, inspect audit/outbox state, and
revoke the old provider credential only after the replacement is verified.

Worker bearers have a stricter atomic lifecycle. The explicit worker-rotation
operation immediately invalidates the old bearer, increments its credential and
fencing generations, fences active runs, and leaves the worker drained. It
returns the replacement exactly once. Store it on the intended machine, restart
the worker, verify its exact provisioned identity/capabilities and heartbeat,
reconcile prior work, and only then resume dispatch. Do not expect the old bearer
to remain usable during verification.

If a worker credential is suspected compromised, stop that native worker and
revoke its bearer immediately rather than waiting for rotation. Revocation
fences active work and is audit-recorded. GitHub installation tokens are
short-lived but cannot be treated as immediately invalid merely because a
PostgreSQL lease ended. A suspected GitHub-token compromise therefore also
requires an owner-approved GitHub-side response: drain the worker, protect the
affected branch, revoke or suspend the App installation as appropriate, rotate
the App private key if its boundary may be affected, and do not resume until all
previously issued installation tokens have expired or been invalidated by
GitHub.
