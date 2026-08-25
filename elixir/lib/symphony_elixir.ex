defmodule SymphonyElixir do
  @moduledoc """
  Entry point for the Symphony orchestrator.
  """

  @doc """
  Start the agent runtime in the current BEAM node.
  """
  @spec start_link() :: Supervisor.on_start()
  def start_link do
    SymphonyElixir.AgentRuntimeSupervisor.start_link([])
  end
end

defmodule SymphonyElixir.Application do
  @moduledoc """
  OTP application entrypoint that starts core supervisors and workers.
  """

  use Application

  @dialyzer {:nowarn_function, start_burrito_cli: 0}

  @impl true
  def start(_type, _args) do
    if burrito_runtime?() do
      start_burrito_cli()
    else
      start_runtime()
    end
  end

  @doc false
  @spec start_runtime() :: Supervisor.on_start()
  def start_runtime do
    :ok = SymphonyElixir.LogFile.configure()
    runtime_mode = Application.get_env(:symphony_elixir, :runtime_mode, :legacy)

    children = runtime_children(runtime_mode)

    Supervisor.start_link(
      children,
      strategy: runtime_strategy(runtime_mode),
      name: SymphonyElixir.Supervisor
    )
  end

  @impl true
  def stop(_state) do
    if Application.get_env(:symphony_elixir, :runtime_mode, :legacy) == :legacy do
      SymphonyElixir.StatusDashboard.render_offline_status()
    end

    :ok
  end

  defp runtime_children(:control_plane) do
    http_options = Application.get_env(:symphony_elixir, :control_plane_http, [])

    [
      SymphonyElixir.Repo,
      SymphonyElixir.ControlPlane.SystemStateRuntimeGuard,
      {Phoenix.PubSub, name: SymphonyElixir.PubSub},
      {SymphonyElixir.HttpServer, http_options},
      SymphonyElixir.ControlPlane.ManualReservationSweeper,
      SymphonyElixir.ControlPlane.JobLeaseSweeper,
      SymphonyElixir.Linear.InboundPoller,
      SymphonyElixir.GitHubApp.PullRequestPoller,
      SymphonyElixir.Integrations.OutboxDispatcher
    ]
  end

  defp runtime_children(:maintenance) do
    raise ArgumentError,
          "maintenance mode starts only the repository through an explicit Mix task; " <>
            "the Symphony application must remain stopped"
  end

  defp runtime_children(:legacy) do
    [
      SymphonyElixir.Repo,
      {Phoenix.PubSub, name: SymphonyElixir.PubSub},
      SymphonyElixir.WorkflowStore,
      SymphonyElixir.AgentRuntimeSupervisor,
      SymphonyElixir.HttpServer,
      SymphonyElixir.StatusDashboard
    ]
  end

  # Loss of the PostgreSQL session lock must terminate every later privileged
  # child before the guard is reacquired. Repo remains available for the guard
  # restart; HTTP, schedulers, and provider loops are all ordered after it.
  defp runtime_strategy(:control_plane), do: :rest_for_one
  defp runtime_strategy(:legacy), do: :one_for_one

  defp start_burrito_cli do
    Task.start_link(fn ->
      SymphonyElixir.CLI.main(
        plain_arguments(),
        &start_runtime/0
      )
    end)
  end

  defp burrito_runtime?, do: System.get_env("__BURRITO") == "1"

  defp plain_arguments, do: Enum.map(:init.get_plain_arguments(), &to_string/1)
end
