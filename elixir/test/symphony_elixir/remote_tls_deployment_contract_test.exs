defmodule SymphonyElixir.RemoteTlsDeploymentContractTest do
  use ExUnit.Case, async: true

  @root Path.expand("../..", __DIR__)

  test "remote TLS is opt-in and cannot broaden the raw coordinator listener" do
    base = read!("compose.yaml")
    overlay = read!("compose.remote-tls.yaml")
    coordinator = service(base, "coordinator")
    proxy = service(overlay, "tls-proxy")

    assert coordinator =~ ~s("127.0.0.1:${SYMPHONY_PORT:-4000}:${SYMPHONY_PORT:-4000}")
    refute coordinator =~ "SYMPHONY_TLS_BIND_ADDRESS"
    assert overlay =~ "explicitly including this overlay is the primary activation"
    assert proxy =~ "profiles: [remote-tls]"

    assert proxy =~
             ~s("${SYMPHONY_TLS_BIND_ADDRESS:?set the approved LAN or VPN IPv4 address}:443:8443")

    assert proxy =~ "SYMPHONY_UPSTREAM_PORT: ${SYMPHONY_PORT:-4000}"

    assert service(overlay, "coordinator") =~
             "SYMPHONY_PUBLIC_URL: https://${SYMPHONY_TLS_HOST:?set the approved TLS hostname}"

    assert service(overlay, "coordinator") =~ ~s(SYMPHONY_COOKIE_SECURE: "true")
  end

  test "proxy identity and certificate inputs fail closed and remain immutable or external" do
    overlay = read!("compose.remote-tls.yaml")
    proxy = service(overlay, "tls-proxy")

    assert proxy =~
             "image: ${SYMPHONY_TLS_PROXY_IMAGE:?set the reviewed Caddy 2 image}@sha256:${SYMPHONY_TLS_PROXY_IMAGE_SHA256:?set its reviewed 64-hex content digest}"

    assert overlay =~
             "file: ${SYMPHONY_TLS_CERTIFICATE_FILE:?set an absolute certificate-chain path outside the repository}"

    assert overlay =~
             "file: ${SYMPHONY_TLS_PRIVATE_KEY_FILE:?set an absolute private-key path outside the repository}"

    refute overlay =~ "tls internal"
    refute overlay =~ "acme"
  end

  test "TLS proxy is least privilege and joins only the edge network" do
    overlay = read!("compose.remote-tls.yaml")
    proxy = service(overlay, "tls-proxy")

    assert proxy =~ ~s(user: "65532:65532")
    refute overlay =~ "SYMPHONY_TLS_PROXY_UID"
    refute overlay =~ "SYMPHONY_TLS_PROXY_GID"
    assert proxy =~ "read_only: true"
    assert proxy =~ "no-new-privileges:true"
    assert proxy =~ "cap_drop:"
    assert proxy =~ "- ALL"
    assert proxy =~ "cap_add:"
    assert proxy =~ "- NET_BIND_SERVICE"
    assert proxy =~ "pids_limit: 128"
    assert proxy =~ "- /tmp:rw,noexec,nosuid,nodev,uid=65532,gid=65532"
    assert proxy =~ "- /config:rw,noexec,nosuid,nodev,uid=65532,gid=65532"
    assert proxy =~ "- /data:rw,noexec,nosuid,nodev,uid=65532,gid=65532"
    assert proxy =~ "networks:\n      - edge"
    refute proxy =~ "- data"
  end

  test "Caddy terminates only the trusted host and preserves worker protocols" do
    caddyfile = read!("docker/Caddyfile.remote-tls")

    assert caddyfile =~ "auto_https off"
    assert caddyfile =~ "admin off"
    assert caddyfile =~ "persist_config off"
    assert caddyfile =~ "strict_sni_host on"
    assert caddyfile =~ "protocols h1 h2"
    assert caddyfile =~ "https://{$SYMPHONY_TLS_HOST}:8443"
    assert caddyfile =~ "tls /run/secrets/tls_certificate /run/secrets/tls_private_key"
    assert caddyfile =~ "reverse_proxy coordinator:{$SYMPHONY_UPSTREAM_PORT}"
    assert caddyfile =~ "preserves Authorization"
    assert caddyfile =~ "WebSocket upgrade/tunneling"
    refute caddyfile =~ "header_up -Authorization"
    refute caddyfile =~ "header_up -*"
  end

  test "preflight is read-only and validates immutable and local inputs" do
    preflight = read!("docker/remote-tls-preflight.ps1")

    assert String.starts_with?(preflight, "#requires -Version 7.0")
    assert preflight =~ "[0-9a-f]{64}"
    assert preflight =~ "must be outside the repository"
    assert preflight =~ "GetAllNetworkInterfaces"
    assert preflight =~ ~s("config", "--format", "json")
    assert preflight =~ "ConvertFrom-Json -AsHashtable"
    assert preflight =~ ~s(-Expected "65532:65532")
    assert preflight =~ ~s(-Expected "127.0.0.1")
    assert preflight =~ "TLS proxy edge-only network"
    assert preflight =~ "TLS proxy approved host bind"
    assert preflight =~ "secure operator cookie"
    assert preflight =~ "proxy upstream port agreement"
    assert preflight =~ "direct secret environment variable"
    refute preflight =~ ~r/\b(up|run|start|create|pull|build|restart|stop|down)\b/
    refute preflight =~ "Set-Content"
    refute preflight =~ "New-Item"
    refute preflight =~ "Remove-Item"
  end

  test "remote ingress guide states the true Compose profile and teardown behavior" do
    guide = File.read!(Path.expand("../docs/remote-tls-ingress.md", @root))

    assert guide =~ "Explicitly adding the overlay"
    assert guide =~ "interpolates every included file before applying profiles"
    assert guide =~ "half-state fails closed"
    assert guide =~ "targeting `tls-proxy`\nauto-enables its profile"
    assert guide =~ "same three-file list and profile"
    assert guide =~ "PowerShell 7 (`pwsh`)"
    assert guide =~ "strict SNI/Host agreement"
  end

  defp read!(relative), do: File.read!(Path.join(@root, relative))

  defp service(compose, name) do
    pattern =
      ~r/^  #{Regex.escape(name)}:\n(?<body>.*?)(?=^  [a-z][a-z0-9_-]*:\n|^(?:secrets|volumes|networks):)/ms

    case Regex.named_captures(pattern, compose) do
      %{"body" => body} -> body
      nil -> flunk("service #{name} was not found")
    end
  end
end
