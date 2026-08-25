import Config

config :phoenix, :json_library, Jason
# Request parameters cross the Phoenix router telemetry boundary before route
# pipelines authenticate or validate them. Keep access logs useful (method,
# path, status, duration) while failing closed on every parameter value,
# including values whose key does not reveal that they contain a credential.
config :phoenix, :filter_parameters, {:keep, []}

config :symphony_elixir,
  ecto_repos: [SymphonyElixir.Repo]

config :symphony_elixir, :repository_credential_rate_limit,
  max_issuances_per_purpose: 4,
  window_seconds: 3_600

config :symphony_elixir, :github_pull_request_polling,
  poll_interval_ms: 30_000,
  initial_delay_ms: 10_000,
  batch_size: 10,
  claim_seconds: 120,
  reconcile_seconds: 30

config :symphony_elixir, SymphonyElixir.Repo,
  migration_primary_key: [name: :id, type: :binary_id],
  migration_foreign_key: [type: :binary_id],
  migration_timestamps: [type: :utc_datetime_usec]

config :symphony_elixir, SymphonyElixirWeb.Endpoint,
  adapter: Bandit.PhoenixAdapter,
  url: [host: "localhost"],
  render_errors: [
    formats: [html: SymphonyElixirWeb.ErrorHTML, json: SymphonyElixirWeb.ErrorJSON],
    layout: false
  ],
  pubsub_server: SymphonyElixir.PubSub,
  live_view: [signing_salt: "symphony-live-view"],
  secret_key_base: String.duplicate("s", 64),
  check_origin: false,
  server: false

if config_env() == :test do
  config :symphony_elixir,
    workflow_file_path: Path.expand("../test/fixtures/startup_workflow.md", __DIR__),
    allow_test_clock_override: true

  config :symphony_elixir, SymphonyElixir.Repo,
    pool: Ecto.Adapters.SQL.Sandbox,
    pool_size: 10
end
