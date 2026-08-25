defmodule SymphonyElixir.OutboundProviderGateTest do
  use ExUnit.Case, async: false

  alias Phoenix.HTML.Safe
  alias SymphonyElixir.ControlPlane.SystemState
  alias SymphonyElixir.GitHub.AgentTool, as: GitHubAgentTool
  alias SymphonyElixir.GitHub.Client, as: LegacyGitHubClient
  alias SymphonyElixir.GitHubApp.Client, as: GitHubAppClient
  alias SymphonyElixir.Linear.AgentTool, as: LinearAgentTool
  alias SymphonyElixir.Linear.ControlPlaneClient, as: LinearClient
  alias SymphonyElixir.Slack.Client, as: SlackClient
  alias SymphonyElixirWeb.ControlPlaneDashboardHTML

  setup do
    previous_runtime_mode = Application.get_env(:symphony_elixir, :runtime_mode)
    previous_provider_setting = Application.get_env(:symphony_elixir, :outbound_providers_enabled)

    Application.put_env(:symphony_elixir, :runtime_mode, :legacy)
    Application.put_env(:symphony_elixir, :outbound_providers_enabled, false)

    on_exit(fn ->
      restore_application_env(:runtime_mode, previous_runtime_mode)
      restore_application_env(:outbound_providers_enabled, previous_provider_setting)
    end)

    :ok
  end

  test "configuration gate fails before any database or provider access" do
    refute SystemState.outbound_providers_enabled?()
    assert SystemState.outbound_provider_status() == :disabled

    assert {:error, :outbound_providers_disabled} =
             SystemState.provider_request_allowed()

    assert {:error, :outbound_providers_disabled} =
             SystemState.provider_calls_allowed()
  end

  test "missing configuration fails closed for control plane and preserves legacy behavior" do
    Application.delete_env(:symphony_elixir, :outbound_providers_enabled)

    Application.put_env(:symphony_elixir, :runtime_mode, :control_plane)
    refute SystemState.outbound_providers_enabled?()

    Application.put_env(:symphony_elixir, :runtime_mode, :legacy)
    assert SystemState.outbound_providers_enabled?()
  end

  test "all built-in GitHub, Linear, and Slack clients reject before transport" do
    parent = self()

    request_fun = fn opts ->
      send(parent, {:unexpected_provider_request, opts})
      {:ok, %{status: 200, body: %{}}}
    end

    assert {:ok, slack} =
             SlackClient.new("https://hooks.slack.com/services/T/B/secret",
               request_fun: request_fun
             )

    assert {:error, :outbound_providers_disabled} =
             SlackClient.deliver(slack, :job_failed, %{title: "RP-1", summary: "blocked"})

    assert {:ok, linear} = LinearClient.new(String.duplicate("l", 32), request_fun: request_fun)

    assert {:error, :outbound_providers_disabled} =
             LinearClient.create_comment(linear, "issue-1", "blocked")

    private_key = :public_key.generate_key({:rsa, 2048, 65_537})
    pem_entry = :public_key.pem_entry_encode(:RSAPrivateKey, private_key)
    private_key_pem = :public_key.pem_encode([pem_entry]) |> IO.iodata_to_binary()

    assert {:ok, github_app} =
             GitHubAppClient.new(
               app_id: "Iv1.stage-zero",
               installation_id: 123,
               private_key_pem: private_key_pem,
               request_fun: request_fun
             )

    assert {:error, :outbound_providers_disabled} =
             GitHubAppClient.repository_token(
               github_app,
               "example/route-planner",
               1_296_269,
               :read
             )

    tracker_settings = %{
      provider: %{
        "api_url" => "https://api.github.com",
        "repo" => "example/route-planner",
        "token" => "github-token"
      }
    }

    legacy_request_fun = fn method, path, params, body, settings ->
      send(parent, {:unexpected_provider_request, {method, path, params, body, settings}})
      {:ok, %{status: 200, body: %{}}}
    end

    assert {:error, :outbound_providers_disabled} =
             LegacyGitHubClient.request("GET", "/user", %{}, nil,
               tracker_settings: tracker_settings,
               request_fun: legacy_request_fun
             )

    refute_receive {:unexpected_provider_request, _request}
  end

  test "provider-native agent tools cannot bypass the gate with an injected client" do
    parent = self()

    github_result =
      GitHubAgentTool.execute(
        "github_api",
        %{"method" => "GET", "path" => "/user"},
        github_client: fn _method, _path, _params, _body, _opts ->
          send(parent, :unexpected_github_tool_request)
          {:ok, %{status: 200, body: %{}}}
        end
      )

    refute github_result["success"]
    assert github_result["output"] =~ "outbound_providers_disabled"

    linear_result =
      LinearAgentTool.execute(
        "linear_graphql",
        %{"query" => "query Viewer { viewer { id } }"},
        linear_client: fn _query, _variables, _opts ->
          send(parent, :unexpected_linear_tool_request)
          {:ok, %{"data" => %{}}}
        end
      )

    refute linear_result["success"]
    assert linear_result["output"] =~ "outbound_providers_disabled"
    refute_receive :unexpected_github_tool_request
    refute_receive :unexpected_linear_tool_request
  end

  test "dashboard prominently reports the disabled state without affecting readiness" do
    html =
      %{
        result: {:error, :database_unavailable},
        csrf_token: "csrf",
        outbound_providers_enabled: false
      }
      |> ControlPlaneDashboardHTML.index()
      |> Safe.to_iodata()
      |> IO.iodata_to_binary()

    assert html =~ "Outbound providers blocked"
    assert html =~ "provider-status-blocked"
    refute html =~ "Outbound providers enabled"
    refute html =~ "provider-status-enabled"
  end

  test "deployment defaults the control-plane kill switch to disabled" do
    root = Path.expand("../..", __DIR__)
    compose = File.read!(Path.join(root, "compose.yaml"))
    environment = File.read!(Path.join(root, ".env.example"))
    runtime = File.read!(Path.join(root, "config/runtime.exs"))

    assert compose =~
             "SYMPHONY_OUTBOUND_PROVIDERS_ENABLED: ${SYMPHONY_OUTBOUND_PROVIDERS_ENABLED:-false}"

    assert environment =~ "SYMPHONY_OUTBOUND_PROVIDERS_ENABLED=false"
    assert runtime =~ ~s(runtime_mode != :control_plane)
  end

  defp restore_application_env(key, nil), do: Application.delete_env(:symphony_elixir, key)
  defp restore_application_env(key, value), do: Application.put_env(:symphony_elixir, key, value)
end
