defmodule SymphonyElixir.Integrations do
  @moduledoc """
  Constructs privileged integration clients from coordinator-only environment
  variables. Client secrets are never stored in PostgreSQL or returned to jobs.
  """

  alias SymphonyElixir.ControlPlane.SystemState
  alias SymphonyElixir.GitHubApp.Client, as: GitHubClient
  alias SymphonyElixir.Linear.ControlPlaneClient, as: LinearClient
  alias SymphonyElixir.Slack.Client, as: SlackClient

  @spec github_client() :: {:ok, GitHubClient.t()} | {:error, term()}
  def github_client do
    with :ok <- SystemState.provider_calls_allowed() do
      GitHubClient.new(
        app_id: System.get_env("GITHUB_APP_ID"),
        installation_id: System.get_env("GITHUB_APP_INSTALLATION_ID"),
        private_key_pem: github_private_key()
      )
    end
  end

  @spec linear_client() :: {:ok, LinearClient.t()} | {:error, term()}
  def linear_client do
    with :ok <- SystemState.provider_calls_allowed() do
      LinearClient.new(System.get_env("LINEAR_API_KEY"))
    end
  end

  @spec slack_client() :: {:ok, SlackClient.t()} | {:error, term()}
  def slack_client do
    with :ok <- SystemState.provider_calls_allowed() do
      SlackClient.new(System.get_env("SLACK_WEBHOOK_URL"))
    end
  end

  @spec dashboard_url(String.t() | nil) :: String.t() | nil
  def dashboard_url(path \\ nil) do
    case System.get_env("SYMPHONY_PUBLIC_URL") do
      value when is_binary(value) ->
        base = String.trim_trailing(String.trim(value), "/")

        if base == "" do
          nil
        else
          base <> normalize_path(path)
        end

      _value ->
        nil
    end
  end

  defp github_private_key do
    case System.get_env("GITHUB_APP_PRIVATE_KEY") do
      value when is_binary(value) -> String.replace(value, "\\n", "\n")
      _value -> nil
    end
  end

  defp normalize_path(nil), do: ""
  defp normalize_path("/" <> _rest = path), do: path
  defp normalize_path(path) when is_binary(path), do: "/" <> path
end
