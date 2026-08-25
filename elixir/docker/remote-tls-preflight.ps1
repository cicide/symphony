#requires -Version 7.0

[CmdletBinding()]
param(
  [string]$SecretsComposeFile = "compose.secrets.yaml"
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

function Get-RequiredEnvironmentValue {
  param([Parameter(Mandatory = $true)][string]$Name)

  $value = [Environment]::GetEnvironmentVariable($Name)
  if ([string]::IsNullOrWhiteSpace($value)) {
    throw "$Name is required."
  }

  return $value.Trim()
}

function Resolve-ExternalFile {
  param(
    [Parameter(Mandatory = $true)][string]$VariableName,
    [Parameter(Mandatory = $true)][string]$RepositoryRoot
  )

  $configuredPath = Get-RequiredEnvironmentValue -Name $VariableName
  if (-not [IO.Path]::IsPathFullyQualified($configuredPath)) {
    throw "$VariableName must be an absolute path."
  }

  $resolvedPath = (Resolve-Path -LiteralPath $configuredPath -ErrorAction Stop).Path
  if (-not (Test-Path -LiteralPath $resolvedPath -PathType Leaf)) {
    throw "$VariableName must identify an existing file."
  }

  $relativePath = [IO.Path]::GetRelativePath($RepositoryRoot, $resolvedPath)
  $parentPrefix = "..$([IO.Path]::DirectorySeparatorChar)"
  if (
    [IO.Path]::IsPathFullyQualified($relativePath) -or
    $relativePath -eq ".." -or
    $relativePath.StartsWith($parentPrefix)
  ) {
    return $resolvedPath
  }

  throw "$VariableName must be outside the repository."
}

function Assert-ExactValue {
  param(
    [Parameter(Mandatory = $true)]$Actual,
    [Parameter(Mandatory = $true)]$Expected,
    [Parameter(Mandatory = $true)][string]$Description
  )

  if ($Actual -ne $Expected) {
    throw "Rendered Compose invariant failed: $Description."
  }
}

function Get-RequiredMapEntry {
  param(
    [Parameter(Mandatory = $true)][Collections.IDictionary]$Map,
    [Parameter(Mandatory = $true)][string]$Key,
    [Parameter(Mandatory = $true)][string]$Description
  )

  if (-not $Map.Contains($Key)) {
    throw "Rendered Compose invariant failed: missing $Description."
  }

  return $Map[$Key]
}

$scriptDirectory = Split-Path -Parent $PSCommandPath
$elixirDirectory = [IO.Path]::GetFullPath((Join-Path $scriptDirectory ".."))
$repositoryRoot = [IO.Path]::GetFullPath((Join-Path $elixirDirectory ".."))

$proxyImage = Get-RequiredEnvironmentValue -Name "SYMPHONY_TLS_PROXY_IMAGE"
if ($proxyImage.Length -gt 255 -or $proxyImage -match "\s" -or $proxyImage.Contains("@")) {
  throw "SYMPHONY_TLS_PROXY_IMAGE must be one reviewed Caddy 2 image name or tag without a digest."
}

$proxyDigest = Get-RequiredEnvironmentValue -Name "SYMPHONY_TLS_PROXY_IMAGE_SHA256"
if ($proxyDigest -cnotmatch "\A[0-9a-f]{64}\z") {
  throw "SYMPHONY_TLS_PROXY_IMAGE_SHA256 must be exactly 64 lowercase hexadecimal characters."
}

$tlsHost = Get-RequiredEnvironmentValue -Name "SYMPHONY_TLS_HOST"
if (
  $tlsHost.EndsWith(".") -or
  $tlsHost.Contains("*") -or
  $tlsHost -ieq "localhost" -or
  [Uri]::CheckHostName($tlsHost) -ne [UriHostNameType]::Dns
) {
  throw "SYMPHONY_TLS_HOST must be one exact non-wildcard DNS hostname."
}

$bindAddressText = Get-RequiredEnvironmentValue -Name "SYMPHONY_TLS_BIND_ADDRESS"
$bindAddress = $null
if (
  -not [Net.IPAddress]::TryParse($bindAddressText, [ref]$bindAddress) -or
  $bindAddress.AddressFamily -ne [Net.Sockets.AddressFamily]::InterNetwork -or
  [Net.IPAddress]::IsLoopback($bindAddress) -or
  $bindAddress.Equals([Net.IPAddress]::Any) -or
  $bindAddress.Equals([Net.IPAddress]::Broadcast) -or
  $bindAddress.GetAddressBytes()[0] -ge 224
) {
  throw "SYMPHONY_TLS_BIND_ADDRESS must be one non-loopback, non-wildcard unicast IPv4 address."
}

$assignedAddresses = @(
  [Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces() |
    Where-Object { $_.OperationalStatus -eq [Net.NetworkInformation.OperationalStatus]::Up } |
    ForEach-Object { $_.GetIPProperties().UnicastAddresses } |
    ForEach-Object { $_.Address.ToString() }
)

if ($assignedAddresses -notcontains $bindAddress.ToString()) {
  throw "SYMPHONY_TLS_BIND_ADDRESS is not assigned to an active local interface."
}

$upstreamPortText = [Environment]::GetEnvironmentVariable("SYMPHONY_PORT")
if ([string]::IsNullOrWhiteSpace($upstreamPortText)) {
  $upstreamPortText = "4000"
} else {
  $upstreamPortText = $upstreamPortText.Trim()
}

$upstreamPort = 0
if (
  -not [int]::TryParse($upstreamPortText, [ref]$upstreamPort) -or
  $upstreamPort -lt 1024 -or
  $upstreamPort -gt 65535
) {
  throw "SYMPHONY_PORT must be an integer from 1024 through 65535 for remote TLS."
}

$certificatePath = Resolve-ExternalFile `
  -VariableName "SYMPHONY_TLS_CERTIFICATE_FILE" `
  -RepositoryRoot $repositoryRoot
$privateKeyPath = Resolve-ExternalFile `
  -VariableName "SYMPHONY_TLS_PRIVATE_KEY_FILE" `
  -RepositoryRoot $repositoryRoot

if ($certificatePath -eq $privateKeyPath) {
  throw "The TLS certificate chain and private key must be separate files."
}

$resolvedSecretsComposeFile = [IO.Path]::GetFullPath(
  (Join-Path $elixirDirectory $SecretsComposeFile)
)
if (-not (Test-Path -LiteralPath $resolvedSecretsComposeFile -PathType Leaf)) {
  throw "The approved secrets Compose file does not exist: $resolvedSecretsComposeFile"
}

$composeArguments = @(
  "compose",
  "-f", (Join-Path $elixirDirectory "compose.yaml"),
  "-f", $resolvedSecretsComposeFile,
  "-f", (Join-Path $elixirDirectory "compose.remote-tls.yaml"),
  "--profile", "remote-tls",
  "config", "--format", "json"
)

$renderedJson = & docker @composeArguments
if ($LASTEXITCODE -ne 0) {
  throw "Docker Compose rejected the remote TLS configuration."
}

try {
  $rendered = $renderedJson | ConvertFrom-Json -AsHashtable -ErrorAction Stop
} catch {
  throw "Docker Compose returned invalid merged JSON."
}

$services = Get-RequiredMapEntry -Map $rendered -Key "services" -Description "services map"
$coordinator = Get-RequiredMapEntry `
  -Map $services `
  -Key "coordinator" `
  -Description "coordinator service"
$proxy = Get-RequiredMapEntry -Map $services -Key "tls-proxy" -Description "TLS proxy service"

Assert-ExactValue `
  -Actual $proxy["user"] `
  -Expected "65532:65532" `
  -Description "TLS proxy numeric user"

$proxyNetworks = @($proxy["networks"].Keys)
Assert-ExactValue `
  -Actual $proxyNetworks.Count `
  -Expected 1 `
  -Description "TLS proxy network count"
Assert-ExactValue `
  -Actual $proxyNetworks[0] `
  -Expected "edge" `
  -Description "TLS proxy edge-only network"

$coordinatorPorts = @($coordinator["ports"])
Assert-ExactValue `
  -Actual $coordinatorPorts.Count `
  -Expected 1 `
  -Description "raw coordinator publication count"
$coordinatorPort = $coordinatorPorts[0]
Assert-ExactValue `
  -Actual $coordinatorPort["host_ip"] `
  -Expected "127.0.0.1" `
  -Description "raw coordinator loopback bind"
Assert-ExactValue `
  -Actual $coordinatorPort["protocol"] `
  -Expected "tcp" `
  -Description "raw coordinator TCP protocol"
Assert-ExactValue `
  -Actual ([int]$coordinatorPort["target"]) `
  -Expected $upstreamPort `
  -Description "raw coordinator target port"
Assert-ExactValue `
  -Actual ([int]$coordinatorPort["published"]) `
  -Expected $upstreamPort `
  -Description "raw coordinator published loopback port"

$proxyPorts = @($proxy["ports"])
Assert-ExactValue `
  -Actual $proxyPorts.Count `
  -Expected 1 `
  -Description "TLS proxy publication count"
$proxyPort = $proxyPorts[0]
Assert-ExactValue `
  -Actual $proxyPort["host_ip"] `
  -Expected $bindAddress.ToString() `
  -Description "TLS proxy approved host bind"
Assert-ExactValue `
  -Actual ([int]$proxyPort["published"]) `
  -Expected 443 `
  -Description "TLS proxy published port"
Assert-ExactValue `
  -Actual ([int]$proxyPort["target"]) `
  -Expected 8443 `
  -Description "TLS proxy container port"
Assert-ExactValue `
  -Actual $proxyPort["protocol"] `
  -Expected "tcp" `
  -Description "TLS proxy TCP-only publication"

$coordinatorEnvironment = Get-RequiredMapEntry `
  -Map $coordinator `
  -Key "environment" `
  -Description "coordinator environment"
$proxyEnvironment = Get-RequiredMapEntry `
  -Map $proxy `
  -Key "environment" `
  -Description "TLS proxy environment"
$expectedOrigin = "https://$tlsHost"

Assert-ExactValue `
  -Actual $coordinatorEnvironment["SYMPHONY_PUBLIC_URL"] `
  -Expected $expectedOrigin `
  -Description "coordinator public HTTPS URL"
Assert-ExactValue `
  -Actual $coordinatorEnvironment["SYMPHONY_CHECK_ORIGINS"] `
  -Expected $expectedOrigin `
  -Description "coordinator exact HTTPS origin"
Assert-ExactValue `
  -Actual $coordinatorEnvironment["SYMPHONY_COOKIE_SECURE"] `
  -Expected "true" `
  -Description "secure operator cookie"
Assert-ExactValue `
  -Actual ([int]$coordinatorEnvironment["SYMPHONY_PORT"]) `
  -Expected $upstreamPort `
  -Description "coordinator runtime port"
Assert-ExactValue `
  -Actual ([int]$proxyEnvironment["SYMPHONY_UPSTREAM_PORT"]) `
  -Expected $upstreamPort `
  -Description "proxy upstream port agreement"
Assert-ExactValue `
  -Actual $proxyEnvironment["SYMPHONY_TLS_HOST"] `
  -Expected $tlsHost `
  -Description "proxy trusted hostname"

$directSecretNamePattern =
  "(?i)(PASSWORD|PRIVATE_KEY|API_KEY|WEBHOOK_URL|SECRET_KEY_BASE|DATABASE_URL|BEARER|TOKEN|TLS_CERTIFICATE)$"

foreach ($serviceName in $services.Keys) {
  $service = $services[$serviceName]
  if (-not $service.Contains("environment")) {
    continue
  }

  foreach ($environmentName in $service["environment"].Keys) {
    if ($environmentName -match $directSecretNamePattern) {
      throw "Rendered Compose invariant failed: direct secret environment variable on $serviceName."
    }
  }
}

Write-Host "Remote TLS inputs and merged Compose configuration passed read-only preflight."
