import Config

parse_positive_integer = fn name, default ->
  case System.get_env(name) do
    nil ->
      default

    value ->
      case Integer.parse(value) do
        {parsed, ""} when parsed > 0 -> parsed
        _ -> raise "#{name} must be a positive integer"
      end
  end
end

parse_boolean = fn name, default ->
  case System.get_env(name) do
    nil -> default
    value when value in ["1", "true", "TRUE", "yes", "YES"] -> true
    value when value in ["0", "false", "FALSE", "no", "NO"] -> false
    _ -> raise "#{name} must be a boolean"
  end
end

require_secret = fn name, minimum_bytes ->
  case System.get_env(name) do
    value when is_binary(value) ->
      value = String.trim(value)

      if byte_size(value) >= minimum_bytes do
        value
      else
        raise "#{name} must contain at least #{minimum_bytes} bytes"
      end

    _value ->
      raise "#{name} is required"
  end
end

runtime_mode =
  case System.get_env(
         "SYMPHONY_RUNTIME_MODE",
         if(config_env() == :prod, do: "control_plane", else: "legacy")
       ) do
    "control_plane" -> :control_plane
    "maintenance" -> :maintenance
    "legacy" -> :legacy
    _value -> raise "SYMPHONY_RUNTIME_MODE must be control_plane, maintenance, or legacy"
  end

config :symphony_elixir, :runtime_mode, runtime_mode

# A control-plane deployment must opt in to all built-in GitHub, Linear, and
# Slack requests. Legacy Symphony keeps its historical provider behavior unless
# an operator explicitly disables it.
outbound_providers_enabled =
  parse_boolean.("SYMPHONY_OUTBOUND_PROVIDERS_ENABLED", runtime_mode != :control_plane)

config :symphony_elixir, :outbound_providers_enabled, outbound_providers_enabled

case System.get_env("SYMPHONY_LOGS_ROOT") do
  nil ->
    :ok

  logs_root ->
    logs_root = String.trim(logs_root)

    if logs_root == "" or Path.type(logs_root) != :absolute do
      raise "SYMPHONY_LOGS_ROOT must be an absolute path"
    end

    config :symphony_elixir, :log_file, Path.join(logs_root, "log/symphony.log")
end

database_url =
  System.get_env("DATABASE_URL") ||
    case config_env() do
      :prod -> raise "DATABASE_URL is required in production"
      :test -> "ecto://postgres:postgres@localhost/symphony_test"
      _ -> "ecto://postgres:postgres@localhost/symphony_dev"
    end

config :symphony_elixir, SymphonyElixir.Repo,
  url: database_url,
  pool_size: parse_positive_integer.("DATABASE_POOL_SIZE", 10),
  ssl: parse_boolean.("DATABASE_SSL", false)

if runtime_mode == :control_plane do
  expected_system_fencing_epoch =
    case System.get_env("SYMPHONY_EXPECTED_FENCING_EPOCH") do
      nil ->
        if config_env() == :prod do
          raise "SYMPHONY_EXPECTED_FENCING_EPOCH is required in the production control plane"
        else
          1
        end

      value ->
        case Integer.parse(value) do
          {epoch, ""} when epoch > 0 -> epoch
          _error -> raise "SYMPHONY_EXPECTED_FENCING_EPOCH must be a positive integer"
        end
    end

  port = parse_positive_integer.("SYMPHONY_PORT", 4000)
  host = System.get_env("SYMPHONY_HTTP_HOST", "0.0.0.0")
  operator_auth_enabled = parse_boolean.("SYMPHONY_OPERATOR_AUTH_ENABLED", true)
  linear_poll_interval_seconds = parse_positive_integer.("LINEAR_SYNC_POLL_INTERVAL_SECONDS", 30)
  linear_initial_delay_seconds = parse_positive_integer.("LINEAR_SYNC_INITIAL_DELAY_SECONDS", 5)
  linear_page_size = parse_positive_integer.("LINEAR_SYNC_PAGE_SIZE", 50)
  linear_max_pages = parse_positive_integer.("LINEAR_SYNC_MAX_PAGES", 10)

  github_pull_request_poll_interval_seconds =
    parse_positive_integer.("GITHUB_PR_POLL_INTERVAL_SECONDS", 30)

  github_pull_request_initial_delay_seconds =
    parse_positive_integer.("GITHUB_PR_INITIAL_DELAY_SECONDS", 10)

  github_pull_request_batch_size = parse_positive_integer.("GITHUB_PR_POLL_BATCH_SIZE", 10)

  repository_credential_max_issuances =
    parse_positive_integer.("SYMPHONY_REPOSITORY_CREDENTIAL_MAX_ISSUANCES", 4)

  repository_credential_window_seconds =
    parse_positive_integer.("SYMPHONY_REPOSITORY_CREDENTIAL_WINDOW_SECONDS", 3_600)

  unless linear_poll_interval_seconds in 5..3600 do
    raise "LINEAR_SYNC_POLL_INTERVAL_SECONDS must be between 5 and 3600"
  end

  unless linear_initial_delay_seconds in 1..300 do
    raise "LINEAR_SYNC_INITIAL_DELAY_SECONDS must be between 1 and 300"
  end

  unless linear_page_size in 1..100 do
    raise "LINEAR_SYNC_PAGE_SIZE must be between 1 and 100"
  end

  unless linear_max_pages in 1..20 do
    raise "LINEAR_SYNC_MAX_PAGES must be between 1 and 20"
  end

  unless github_pull_request_poll_interval_seconds in 5..3600 do
    raise "GITHUB_PR_POLL_INTERVAL_SECONDS must be between 5 and 3600"
  end

  unless github_pull_request_initial_delay_seconds in 1..300 do
    raise "GITHUB_PR_INITIAL_DELAY_SECONDS must be between 1 and 300"
  end

  unless github_pull_request_batch_size in 1..50 do
    raise "GITHUB_PR_POLL_BATCH_SIZE must be between 1 and 50"
  end

  unless repository_credential_max_issuances in 1..20 do
    raise "SYMPHONY_REPOSITORY_CREDENTIAL_MAX_ISSUANCES must be between 1 and 20"
  end

  unless repository_credential_window_seconds in 60..86_400 do
    raise "SYMPHONY_REPOSITORY_CREDENTIAL_WINDOW_SECONDS must be between 60 and 86400"
  end

  if config_env() == :prod and not operator_auth_enabled do
    raise "SYMPHONY_OPERATOR_AUTH_ENABLED must remain enabled in the production control plane"
  end

  operator_username = System.get_env("SYMPHONY_OPERATOR_USERNAME", "operator") |> String.trim()
  operator_username_pattern = ~r/\A[A-Za-z0-9][A-Za-z0-9@._:+\/-]{0,127}\z/

  if not Regex.match?(operator_username_pattern, operator_username) do
    raise "SYMPHONY_OPERATOR_USERNAME must match the manual operator identity format"
  end

  operator_password =
    if operator_auth_enabled do
      require_secret.("SYMPHONY_OPERATOR_PASSWORD", 16)
    end

  secret_key_base =
    if config_env() == :prod do
      require_secret.("SYMPHONY_SECRET_KEY_BASE", 64)
    else
      System.get_env("SYMPHONY_SECRET_KEY_BASE", String.duplicate("d", 64))
    end

  default_origins = "http://127.0.0.1:#{port},http://localhost:#{port}"

  check_origins =
    System.get_env("SYMPHONY_CHECK_ORIGINS", default_origins)
    |> String.split(",", trim: true)
    |> Enum.map(&String.trim/1)
    |> Enum.map(fn origin ->
      case URI.parse(origin) do
        %URI{
          scheme: scheme,
          host: origin_host,
          path: path,
          query: nil,
          fragment: nil,
          userinfo: nil
        }
        when scheme in ["http", "https"] and is_binary(origin_host) and origin_host != "" and
               path in [nil, ""] ->
          origin

        _uri ->
          raise "SYMPHONY_CHECK_ORIGINS must contain only HTTP(S) origins without paths"
      end
    end)

  if check_origins == [] do
    raise "SYMPHONY_CHECK_ORIGINS must contain at least one trusted origin"
  end

  config :symphony_elixir, :control_plane_http, host: host, port: port
  config :symphony_elixir, :expected_system_fencing_epoch, expected_system_fencing_epoch

  config :symphony_elixir, :linear_inbound_sync,
    poll_interval_ms: linear_poll_interval_seconds * 1_000,
    initial_delay_ms: linear_initial_delay_seconds * 1_000,
    page_size: linear_page_size,
    max_pages: linear_max_pages

  config :symphony_elixir, :github_pull_request_polling,
    poll_interval_ms: github_pull_request_poll_interval_seconds * 1_000,
    initial_delay_ms: github_pull_request_initial_delay_seconds * 1_000,
    batch_size: github_pull_request_batch_size,
    claim_seconds: 120,
    reconcile_seconds: github_pull_request_poll_interval_seconds

  config :symphony_elixir, :repository_credential_rate_limit,
    max_issuances_per_purpose: repository_credential_max_issuances,
    window_seconds: repository_credential_window_seconds

  config :symphony_elixir, :operator_auth,
    enabled: operator_auth_enabled,
    username: operator_username,
    password: operator_password

  config :symphony_elixir, SymphonyElixirWeb.Endpoint,
    secret_key_base: secret_key_base,
    check_origin: check_origins,
    session_options: [secure: parse_boolean.("SYMPHONY_COOKIE_SECURE", false)]
end
