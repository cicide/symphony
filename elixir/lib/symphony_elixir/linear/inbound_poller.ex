defmodule SymphonyElixir.Linear.InboundPoller do
  @moduledoc """
  Periodically repairs control-plane planning state from configured Linear
  projects.

  Polling and GitHub ref resolution use bounded provider clients. Provider
  failures are reduced to stable error codes before logging, and one failed
  project does not prevent reconciliation of another.
  """

  use GenServer

  require Logger

  import Ecto.Query

  alias SymphonyElixir.ControlPlane.LinearSync
  alias SymphonyElixir.ControlPlane.Project
  alias SymphonyElixir.ControlPlane.Repository
  alias SymphonyElixir.ControlPlane.SystemState
  alias SymphonyElixir.GitHubApp.Client, as: GitHubClient
  alias SymphonyElixir.Integrations
  alias SymphonyElixir.Linear.ControlPlaneClient
  alias SymphonyElixir.Linear.InboundConfig
  alias SymphonyElixir.Repo

  @default_poll_interval_ms 30_000
  @default_initial_delay_ms 5_000
  @default_page_size 50
  @default_max_pages 10

  @type poll_summary :: %{
          configured_projects: non_neg_integer(),
          synced_projects: non_neg_integer(),
          failed_projects: non_neg_integer(),
          work_items: non_neg_integer(),
          jobs_created: non_neg_integer(),
          jobs_deferred: non_neg_integer()
        }

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @spec run_once(keyword()) :: {:ok, poll_summary()} | {:error, atom()}
  def run_once(opts \\ []) do
    provider_gate_fun =
      Keyword.get(opts, :provider_gate_fun, &SystemState.provider_calls_allowed/0)

    case provider_gate_fun.() do
      :ok ->
        opts
        |> Keyword.get(:projects_fun, &list_projects/0)
        |> then(& &1.())
        |> parse_projects()
        |> poll_projects(opts)

      {:error, reason} when is_atom(reason) ->
        {:error, reason}

      _invalid_gate_result ->
        {:error, :invalid_provider_gate_result}
    end
  rescue
    _error -> {:error, :linear_inbound_sync_failed}
  end

  @impl true
  @spec init(keyword()) :: {:ok, map()}
  def init(opts) do
    defaults = Application.get_env(:symphony_elixir, :linear_inbound_sync, [])
    poll_interval_ms = Keyword.get(opts, :poll_interval_ms, Keyword.get(defaults, :poll_interval_ms, @default_poll_interval_ms))
    initial_delay_ms = Keyword.get(opts, :initial_delay_ms, Keyword.get(defaults, :initial_delay_ms, @default_initial_delay_ms))

    state = %{
      poll_interval_ms: poll_interval_ms,
      run_opts: Keyword.drop(opts, [:name, :poll_interval_ms, :initial_delay_ms])
    }

    Process.send_after(self(), :poll, initial_delay_ms)
    {:ok, state}
  end

  @impl true
  @spec handle_info(:poll, map()) :: {:noreply, map()}
  def handle_info(:poll, state) do
    case run_once(state.run_opts) do
      {:ok, summary} ->
        Logger.info(
          "Linear inbound sync completed configured_projects=#{summary.configured_projects} " <>
            "synced_projects=#{summary.synced_projects} failed_projects=#{summary.failed_projects} " <>
            "work_items=#{summary.work_items} jobs_created=#{summary.jobs_created} " <>
            "jobs_deferred=#{summary.jobs_deferred}"
        )

      {:error, :outbound_providers_disabled} ->
        Logger.debug("Linear inbound sync paused: outbound_providers_disabled")

      {:error, reason} ->
        Logger.warning("Linear inbound sync failed code=#{error_code(reason)}")
    end

    Process.send_after(self(), :poll, state.poll_interval_ms)
    {:noreply, state}
  end

  defp parse_projects(projects) when is_list(projects) do
    Enum.reduce(projects, {[], 0}, fn project, {configured, invalid_count} ->
      case InboundConfig.from_project(project) do
        {:ok, config} ->
          {[{project, config} | configured], invalid_count}

        :disabled ->
          {configured, invalid_count}

        {:error, reason} ->
          Logger.warning("Linear inbound project configuration rejected project_id=#{project.id} code=#{error_code(reason)}")
          {configured, invalid_count + 1}
      end
    end)
    |> then(fn {configured, invalid_count} -> {Enum.reverse(configured), invalid_count} end)
  end

  defp parse_projects(_projects), do: {[], 1}

  defp poll_projects({[], invalid_count}, _opts) do
    {:ok, empty_poll_summary(invalid_count)}
  end

  defp poll_projects({configured, invalid_count}, opts) do
    linear_client_fun = Keyword.get(opts, :linear_client_fun, &Integrations.linear_client/0)

    case linear_client_fun.() do
      {:ok, linear_client} ->
        github_client = github_client(opts)
        summary = %{empty_poll_summary(invalid_count) | configured_projects: length(configured)}

        configured
        |> Enum.reduce(summary, fn project_config, acc ->
          poll_project(project_config, linear_client, github_client, opts, acc)
        end)
        |> then(&{:ok, &1})

      {:error, reason} ->
        Logger.warning("Linear inbound client unavailable code=#{error_code(reason)}")

        {:ok,
         %{
           empty_poll_summary(invalid_count + length(configured))
           | configured_projects: length(configured)
         }}
    end
  end

  defp poll_project({project, config}, linear_client, github_client, opts, summary) do
    fetch_fun = Keyword.get(opts, :fetch_fun, &ControlPlaneClient.fetch_project_issues/3)
    sync_fun = Keyword.get(opts, :sync_fun, &LinearSync.sync_project/3)
    repositories_fun = Keyword.get(opts, :repositories_fun, &list_repositories/1)
    page_size = setting(opts, :page_size, @default_page_size)
    max_pages = setting(opts, :max_pages, @default_max_pages)

    with {:ok, issues} <- fetch_fun.(linear_client, config.project_slug, page_size: page_size, max_pages: max_pages),
         repositories when is_list(repositories) <- repositories_fun.(project.id),
         base_shas <- resolve_base_shas(config, issues, repositories, github_client, opts),
         {:ok, sync_summary} <- sync_fun.(project.id, issues, base_shas: base_shas) do
      summary
      |> Map.update!(:synced_projects, &(&1 + 1))
      |> Map.update!(:work_items, &(&1 + sync_summary.work_items))
      |> Map.update!(:jobs_created, &(&1 + sync_summary.jobs_created))
      |> Map.update!(:jobs_deferred, &(&1 + sync_summary.jobs_deferred))
    else
      {:error, reason} ->
        Logger.warning("Linear inbound project sync failed project_id=#{project.id} code=#{error_code(reason)}")
        Map.update!(summary, :failed_projects, &(&1 + 1))

      _unexpected ->
        Logger.warning("Linear inbound project sync failed project_id=#{project.id} code=invalid_provider_result")
        Map.update!(summary, :failed_projects, &(&1 + 1))
    end
  end

  defp github_client(opts) do
    github_client_fun = Keyword.get(opts, :github_client_fun, &Integrations.github_client/0)

    case github_client_fun.() do
      {:ok, client} ->
        client

      {:error, reason} ->
        Logger.warning("GitHub base-ref resolver unavailable code=#{error_code(reason)}")
        nil
    end
  end

  defp resolve_base_shas(_config, _issues, _repositories, nil, _opts), do: %{}

  defp resolve_base_shas(config, issues, repositories, github_client, opts) do
    head_fun = Keyword.get(opts, :head_fun, &GitHubClient.default_branch_head/4)

    selected_repositories(config, issues, repositories)
    |> Enum.reduce(%{}, fn repository, base_shas ->
      resolve_base_sha(head_fun, github_client, repository, repository.github_repository_id, base_shas)
    end)
  end

  defp resolve_base_sha(head_fun, github_client, repository, repository_id, base_shas) do
    case head_fun.(github_client, repository.full_name, repository_id, repository.default_branch) do
      {:ok, sha} ->
        Map.put(base_shas, String.downcase(repository.full_name), sha)

      {:error, reason} ->
        Logger.warning("GitHub base-ref resolution failed repository=#{repository.full_name} code=#{error_code(reason)}")

        base_shas
    end
  end

  defp selected_repositories(config, issues, repositories) do
    repositories_by_name = Map.new(repositories, &{String.downcase(&1.full_name), &1})

    eligible_issues =
      issues
      |> Enum.filter(&InboundConfig.eligible?(config, &1))

    route_names =
      eligible_issues
      |> Enum.flat_map(&InboundConfig.repositories_for(config, &1))
      |> infer_single_repository(config, repositories, eligible_issues != [])
      |> Enum.uniq()

    Enum.flat_map(route_names, fn name ->
      case Map.fetch(repositories_by_name, String.downcase(name)) do
        {:ok, repository} -> [repository]
        :error -> []
      end
    end)
  end

  defp infer_single_repository([], config, [%Repository{full_name: repository}], true) do
    if is_nil(config.default_repository) and map_size(config.repository_routes) == 0,
      do: [repository],
      else: []
  end

  defp infer_single_repository(route_names, _config, _repositories, _eligible?), do: route_names

  defp list_projects, do: Repo.all(from(project in Project, order_by: [asc: project.id]))

  defp list_repositories(project_id) do
    Repo.all(from(repository in Repository, where: repository.project_id == ^project_id))
  end

  defp setting(opts, key, default) do
    application_settings = Application.get_env(:symphony_elixir, :linear_inbound_sync, [])
    Keyword.get(opts, key, Keyword.get(application_settings, key, default))
  end

  defp error_code(%Ecto.Changeset{}), do: "persistence_validation"
  defp error_code({:linear_status, status}) when is_integer(status), do: "linear_status_#{status}"
  defp error_code({:github_status, status, _body}) when is_integer(status), do: "github_status_#{status}"
  defp error_code(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp error_code(_reason), do: "provider_failure"

  defp empty_poll_summary(failed_projects) do
    %{
      configured_projects: 0,
      synced_projects: 0,
      failed_projects: failed_projects,
      work_items: 0,
      jobs_created: 0,
      jobs_deferred: 0
    }
  end
end
