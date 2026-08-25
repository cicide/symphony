# Optional same-host HTTPS ingress

The base Docker Compose deployment is deliberately loopback-only. It publishes
the coordinator's raw HTTP port only on `127.0.0.1` and is sufficient for the
initial same-PC evaluation. Remote Mac, LAN, or pfSense IPSec participation is
not approved merely because the base stack is healthy.

[`elixir/compose.remote-tls.yaml`](../elixir/compose.remote-tls.yaml) is an
optional Caddy 2 overlay for that later step. Nothing includes or starts it by
default. Explicitly adding the overlay to the Compose file list is the primary
gate; `--profile remote-tls` selects its proxy service during normal lifecycle
commands. It terminates HTTPS on one explicitly selected host IPv4 address,
joins only the Compose `edge` network, and forwards to the coordinator's same
bounded `SYMPHONY_PORT` (default 4000). PostgreSQL remains on the internal
`data` network and has no host port. Caddy preserves the `Authorization` header
and supports WebSocket upgrade/tunneling; worker bearer and dashboard
authentication remain mandatory.

Compose interpolates every included file before applying profiles. Therefore,
including the overlay without its required TLS inputs fails immediately even if
the profile was not selected. If every input exists but the profile is omitted,
the coordinator receives the HTTPS-only origin/cookie settings while the proxy
stays absent; that half-state fails closed because the raw listener remains on
loopback and remote HTTPS is unavailable. Explicitly targeting `tls-proxy`
auto-enables its profile under Compose semantics, so do not use service-targeted
`up` as a preflight command.

The overlay performs no ACME enrollment. The operator owns certificate issuance,
renewal, and trust distribution. Its Caddy admin API, automatic certificate
management, and plaintext redirect listener are disabled.

The proxy user and tmpfs ownership are hardcoded to numeric nonroot UID/GID
65532; environment or `.env` values cannot override them. It has a read-only root,
`no-new-privileges`, all capabilities dropped, then only `NET_BIND_SERVICE`
added back. The reviewed official Caddy binary carries that file capability and
Linux refuses to execute it when it is absent from the bounding set. Caddy still
listens on unprivileged container port 8443; only Docker publishes host port
443. Caddy enforces strict SNI/Host agreement and accepts only HTTP/1.1 and
HTTP/2 over TCP; HTTP/3/UDP is disabled.

## Activation prerequisites

Do not include or start the overlay until the owner has explicitly approved the
deployment/network exposure and any certificate or private-key creation or
update. Record the approval and all of these reviewed inputs:

- one Caddy 2-compatible image name/tag plus its independently verified
  immutable `sha256` content digest;
- one exact DNS hostname, with no wildcard, whose A record resolves to the
  approved coordinator-host LAN or VPN IPv4 address;
- one exact, active, non-loopback host IPv4 address. Do not use `0.0.0.0`, a WAN
  address, or an address shared with an unintended interface;
- a PEM certificate chain whose SAN covers that exact hostname, its separate PEM
  private key, expiry/renewal ownership, and a CA chain trusted by Windows, the
  Mac, and every future worker;
- certificate and key files in an approved ACL-protected directory outside this
  repository. Only the deployment administrator and the Docker service boundary
  may read the private key;
- Windows host-firewall and pfSense rules allowing TCP 443 only from the
  explicitly approved LAN/IPSec source subnets. WAN ingress and forwarding are
  prohibited, and TCP 4000 remains loopback-only;
- a working authenticated dashboard account and separately provisioned worker
  bearers. VPN membership and a valid TLS certificate are transport controls,
  not application identity.

DNS, certificate trust, firewall rules, image selection, and secret updates are
operator-owned prerequisites; this repository does not make those changes.

## Read-only Docker Desktop preflight

Run from `elixir/` with PowerShell 7 (`pwsh`) after the ordinary secret overlay
has been approved and created. Windows PowerShell 5.1 is not supported. The
values below are placeholders, not approved image, network, or certificate
choices:

```powershell
$env:SYMPHONY_TLS_PROXY_IMAGE = 'caddy:REVIEWED_VERSION'
$env:SYMPHONY_TLS_PROXY_IMAGE_SHA256 = 'REPLACE_WITH_REVIEWED_64_LOWERCASE_HEX_DIGEST'
$env:SYMPHONY_TLS_HOST = 'coordinator.example.internal'
$env:SYMPHONY_TLS_BIND_ADDRESS = '192.0.2.10'
$env:SYMPHONY_TLS_CERTIFICATE_FILE = 'C:\approved-secrets\coordinator-chain.pem'
$env:SYMPHONY_TLS_PRIVATE_KEY_FILE = 'C:\approved-secrets\coordinator-key.pem'

pwsh -NoProfile -File .\docker\remote-tls-preflight.ps1
```

The preflight reads environment values, confirms the certificate/key paths are
existing absolute files outside the repository, confirms the bind address is an
active local non-loopback IPv4 address, requires a lowercase 64-hex digest, and
requires `SYMPHONY_PORT` to be 1024-65535. It renders merged Compose JSON and
checks the exact nonroot user, edge-only proxy network, loopback-only raw port,
exact TLS bind/port, TCP-only publication, secure cookie and single HTTPS
origin, proxy/coordinator upstream-port agreement, and absence of direct secret
environment variables. It does not print the JSON or secret file contents.

Its only external action is `docker compose ... config --format json`; it does
not create files, pull an image, start a container, change DNS/firewalls, or
expose a port. Missing overlay inputs also cause Compose interpolation to fail.

Do not store the private key content in `.env`, Compose YAML, Git, PostgreSQL, or
a worker workspace. Compose receives only the approved external file path and
mounts the key into the proxy as a file secret.

## Approved validation and activation

After explicit deployment approval, validate the reviewed image and certificate
pair before opening a firewall path. These commands may pull the digest-pinned
image and create a short-lived validation container, so they are intentionally
outside the read-only preflight:

```powershell
$TlsComposeFiles = @(
  '-f', 'compose.yaml',
  '-f', 'compose.secrets.yaml',
  '-f', 'compose.remote-tls.yaml'
)

docker compose @TlsComposeFiles --profile remote-tls run --rm --no-deps `
  tls-proxy caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile

docker compose @TlsComposeFiles --profile remote-tls up --detach --wait `
  postgres migrator coordinator tls-proxy
```

Use that same three-file list and profile for every later inspection, stop, or
removal. Omitting the overlay describes a different project model and can leave
the proxy container outside the requested operation:

```powershell
docker compose @TlsComposeFiles --profile remote-tls stop tls-proxy

# Full-stack removal is a separate approved operation. Never add --volumes.
docker compose @TlsComposeFiles --profile remote-tls down
```

Before accepting a remote worker:

1. Inspect `docker compose @TlsComposeFiles --profile remote-tls ps` and prove
   that only the proxy publishes the approved host IPv4 on TCP 443 while the raw
   coordinator still publishes only `127.0.0.1:4000`.
2. From each approved LAN and IPSec path, resolve the exact hostname, validate
   the complete certificate chain and hostname without an insecure TLS bypass,
   and request `https://HOST/healthz`.
3. Prove that an unapproved source subnet cannot connect, the WAN cannot connect,
   a different Host/SNI is rejected, unauthenticated dashboard access is denied,
   and an invalid worker bearer is denied.
4. Set each approved remote worker's `SYMPHONY_COORDINATOR_URL` to the exact
   `https://HOST` origin. Confirm its identity, repository scope, capabilities,
   heartbeat, and one synthetic non-provider claim before enabling pilot work.
5. Inspect bounded proxy/coordinator logs without printing request credentials.
   The Caddyfile does not enable HTTP access logging.

Certificate/key replacement is a secret update and requires a new explicit
approval. Re-run the preflight and Caddy validation, then deliberately recreate
only `tls-proxy`; Caddy does not manage renewal in this deployment.

## First-release limits

- Host publication is intentionally limited to one IPv4 address and fixed TCP
  port 443. IPv6 requires a separately reviewed extension and firewall policy.
- TLS ends at the same-host proxy. The edge-network hop to the coordinator is
  HTTP inside Docker; the proxy has no route to the internal data network.
- This overlay provides server TLS, not mutual TLS. Dashboard credentials and
  worker bearer/fencing checks remain the application identities.
- Proxmox/Linux service management, host firewall automation, certificate
  renewal automation, and off-host monitoring remain separate deployment work.
