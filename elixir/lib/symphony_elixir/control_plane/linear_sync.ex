defmodule SymphonyElixir.ControlPlane.LinearSync do
  @moduledoc """
  Transactionally reconciles bounded Linear issue snapshots into work items and
  safe agent jobs.

  The project row is locked for the reconciliation, which serializes concurrent
  pollers without requiring a second scheduling authority. Linear input can
  create only `:agent` jobs. A job is deferred unless its repository and a
  trusted, current default-branch SHA have both been resolved by the caller.
  """

  import Ecto.Query

  alias SymphonyElixir.ControlPlane
  alias SymphonyElixir.ControlPlane.Job
  alias SymphonyElixir.ControlPlane.Project
  alias SymphonyElixir.ControlPlane.Repository
  alias SymphonyElixir.ControlPlane.SystemState
  alias SymphonyElixir.ControlPlane.WorkItem
  alias SymphonyElixir.Linear.InboundConfig
  alias SymphonyElixir.Repo

  @sync_cancel_reasons ["linear_sync_ineligible", "linear_sync_route_changed"]
  @safe_sha ~r/\A(?:[a-fA-F0-9]{40}|[a-fA-F0-9]{64})\z/

  @type summary :: %{
          work_items: non_neg_integer(),
          jobs_created: non_neg_integer(),
          jobs_updated: non_neg_integer(),
          jobs_canceled: non_neg_integer(),
          jobs_deferred: non_neg_integer()
        }

  @spec sync_project(Ecto.UUID.t(), [map()], keyword()) ::
          {:ok, summary()} | {:error, Ecto.Changeset.t() | atom() | term()}
  def sync_project(project_id, issues, opts \\ []) when is_list(issues) and is_list(opts) do
    test_now = Keyword.get(opts, :now)
    base_shas = Keyword.get(opts, :base_shas, %{})

    with true <- is_nil(test_now) or match?(%DateTime{}, test_now),
         true <- is_map(base_shas) do
      Repo.transaction(fn ->
        now = SystemState.transaction_timestamp!(test_now)
        sync_project_in_transaction(project_id, issues, now, base_shas)
      end)
    else
      _invalid -> {:error, :invalid_linear_sync_options}
    end
  end

  defp sync_project_in_transaction(project_id, issues, now, base_shas) do
    project =
      Repo.one(from(project in Project, where: project.id == ^project_id, lock: "FOR UPDATE")) ||
        Repo.rollback(:project_not_found)

    config =
      case InboundConfig.from_project(project) do
        {:ok, config} -> config
        :disabled -> Repo.rollback(:linear_sync_disabled)
        {:error, reason} -> Repo.rollback(reason)
      end

    repositories =
      Repo.all(from(repository in Repository, where: repository.project_id == ^project.id))

    Enum.reduce(issues, empty_summary(), fn issue, summary ->
      sync_issue(project, config, repositories, issue, now, base_shas, summary)
    end)
  end

  defp sync_issue(project, config, repositories, issue, now, base_shas, summary) do
    validate_issue!(issue)

    eligible = InboundConfig.eligible?(config, issue)
    routes = resolve_routes(config, issue, repositories)
    route_decision = route_decision(eligible, routes, base_shas)
    orchestration_status = orchestration_status(config, issue, route_decision)

    work_item =
      upsert_work_item(project, issue, now, orchestration_status, route_snapshot(eligible, routes, route_decision))

    updated_summary = Map.update!(summary, :work_items, &(&1 + 1))

    case route_decision do
      {:ready, resolved_routes} ->
        reconcile_ready_jobs(project, config, work_item, issue, resolved_routes, now, updated_summary)

      {:deferred, _reason} ->
        Map.update!(updated_summary, :jobs_deferred, &(&1 + 1))

      :ineligible ->
        cancel_queued_jobs(work_item.id, [], "linear_sync_ineligible", now, updated_summary)
    end
  end

  defp validate_issue!(%{
         id: id,
         identifier: identifier,
         title: title,
         priority: priority,
         state: %{"name" => state_name},
         labels: labels,
         blockers: blockers
       })
       when is_binary(id) and is_binary(identifier) and is_binary(title) and is_integer(priority) and
              is_binary(state_name) and is_list(labels) and is_list(blockers),
       do: :ok

  defp validate_issue!(_issue), do: Repo.rollback(:invalid_linear_issue)

  defp resolve_routes(config, issue, repositories) do
    configured_routes = InboundConfig.repositories_for(config, issue)

    route_names =
      case {configured_routes, config.default_repository, map_size(config.repository_routes), repositories} do
        {[], nil, 0, [%Repository{full_name: only_repository}]} -> [only_repository]
        _configuration -> configured_routes
      end

    repositories_by_name = Map.new(repositories, &{String.downcase(&1.full_name), &1})

    resolved =
      Enum.map(route_names, fn name ->
        {name, Map.get(repositories_by_name, String.downcase(name))}
      end)

    cond do
      resolved == [] -> {:error, :missing_repository_route}
      Enum.any?(resolved, fn {_name, repository} -> is_nil(repository) end) -> {:error, :unknown_repository_route}
      true -> {:ok, Enum.map(resolved, fn {_name, repository} -> repository end)}
    end
  end

  defp route_decision(false, _routes, _base_shas), do: :ineligible
  defp route_decision(true, {:error, reason}, _base_shas), do: {:deferred, reason}

  defp route_decision(true, {:ok, repositories}, base_shas) do
    resolved =
      Enum.map(repositories, fn repository ->
        {repository, trusted_base_sha(base_shas, repository)}
      end)

    if Enum.all?(resolved, fn {_repository, sha} -> is_binary(sha) end) do
      {:ready, resolved}
    else
      {:deferred, :missing_base_sha}
    end
  end

  defp trusted_base_sha(base_shas, repository) do
    value =
      Map.get(base_shas, repository.id) ||
        Map.get(base_shas, repository.full_name) ||
        Map.get(base_shas, String.downcase(repository.full_name))

    if is_binary(value) and Regex.match?(@safe_sha, value), do: String.downcase(value)
  end

  defp upsert_work_item(project, issue, now, orchestration_status, routing_snapshot) do
    existing =
      Repo.one(
        from(work_item in WorkItem,
          where:
            work_item.project_id == ^project.id and work_item.tracker_kind == :linear and
              work_item.external_id == ^issue.id,
          lock: "FOR UPDATE"
        )
      )

    tracker_snapshot =
      ((existing && existing.tracker_snapshot) || %{})
      |> Map.merge(issue_snapshot(issue))
      |> Map.put("routing", routing_snapshot)

    attrs = %{
      project_id: project.id,
      tracker_kind: :linear,
      external_id: issue.id,
      identifier: issue.identifier,
      title: issue.title,
      description: Map.get(issue, :description),
      state: issue.state["name"],
      priority: issue.priority,
      url: Map.get(issue, :url),
      branch_name: Map.get(issue, :branch_name),
      labels: issue.labels,
      blocked_by: Enum.map(issue.blockers, & &1["identifier"]) |> Enum.reject(&is_nil/1) |> Enum.uniq(),
      tracker_snapshot: tracker_snapshot,
      orchestration_status: preserve_active_status(existing, orchestration_status),
      last_synced_at: now
    }

    changeset = WorkItem.changeset(existing || %WorkItem{}, attrs)

    case Repo.insert_or_update(changeset) do
      {:ok, work_item} -> work_item
      {:error, changeset} -> Repo.rollback(changeset)
    end
  end

  defp issue_snapshot(issue) do
    %{
      "source" => %{
        "project" => Map.get(issue, :project, %{}),
        "assignee" => Map.get(issue, :assignee),
        "created_at" => Map.get(issue, :created_at),
        "updated_at" => Map.get(issue, :updated_at),
        "linear_branch_name" => Map.get(issue, :branch_name)
      },
      "relations" => %{"blocked_by" => issue.blockers}
    }
  end

  defp route_snapshot(eligible, routes, decision) do
    repositories =
      case routes do
        {:ok, repositories} -> Enum.map(repositories, & &1.full_name)
        {:error, _reason} -> []
      end

    %{
      "eligible" => eligible,
      "repositories" => repositories,
      "status" => route_status(decision)
    }
  end

  defp route_status({:ready, _routes}), do: "ready"
  defp route_status({:deferred, reason}), do: Atom.to_string(reason)
  defp route_status(:ineligible), do: "ineligible"

  defp preserve_active_status(%WorkItem{orchestration_status: :active}, status)
       when status not in [:completed, :canceled],
       do: :active

  defp preserve_active_status(_work_item, status), do: status

  defp orchestration_status(config, issue, :ineligible) do
    cond do
      state_type(issue) == "canceled" -> :canceled
      InboundConfig.terminal?(config, issue) -> :completed
      InboundConfig.blocked?(config, issue) -> :blocked
      true -> :pending
    end
  end

  defp orchestration_status(_config, _issue, {:deferred, _reason}), do: :blocked
  defp orchestration_status(_config, _issue, {:ready, _routes}), do: :pending

  defp state_type(issue) do
    case issue |> Map.get(:state, %{}) |> Map.get("type") do
      value when is_binary(value) -> String.downcase(value)
      _value -> ""
    end
  end

  defp reconcile_ready_jobs(project, config, work_item, issue, routes, now, summary) do
    selected_repository_ids = Enum.map(routes, fn {repository, _sha} -> repository.id end)
    summary = cancel_queued_jobs(work_item.id, selected_repository_ids, "linear_sync_route_changed", now, summary)

    Enum.reduce(routes, summary, fn {repository, base_sha}, acc ->
      upsert_agent_job(project, config, work_item, issue, repository, base_sha, now, acc)
    end)
  end

  defp upsert_agent_job(project, config, work_item, issue, repository, base_sha, now, summary) do
    existing =
      Repo.one(
        from(job in Job,
          where:
            job.work_item_id == ^work_item.id and job.repository_id == ^repository.id and
              job.kind == :agent,
          order_by: [desc: job.inserted_at],
          limit: 1,
          lock: "FOR UPDATE"
        )
      )

    attrs = %{
      work_item_id: work_item.id,
      repository_id: repository.id,
      kind: :agent,
      priority: issue.priority,
      required_capabilities: InboundConfig.capabilities_for(config, issue),
      payload: agent_payload(project, config, issue, repository, base_sha)
    }

    cond do
      is_nil(existing) ->
        case ControlPlane.enqueue_job(Map.put(attrs, :actor, "linear-sync")) do
          {:ok, _job} -> Map.update!(summary, :jobs_created, &(&1 + 1))
          {:error, reason} -> Repo.rollback(reason)
        end

      existing.status == :queued ->
        update_job(existing, attrs)
        Map.update!(summary, :jobs_updated, &(&1 + 1))

      resumable_sync_cancellation?(existing) ->
        update_job(existing, Map.merge(attrs, %{status: :queued, completed_at: nil, last_error: nil, available_at: now}))
        Map.update!(summary, :jobs_updated, &(&1 + 1))

      true ->
        summary
    end
  end

  defp update_job(job, attrs) do
    case job |> Job.changeset(attrs) |> Repo.update() do
      {:ok, updated_job} -> updated_job
      {:error, changeset} -> Repo.rollback(changeset)
    end
  end

  defp resumable_sync_cancellation?(job) do
    job.status == :canceled and job.attempt_count == 0 and job.last_error in @sync_cancel_reasons
  end

  defp cancel_queued_jobs(work_item_id, retained_repository_ids, reason, now, summary) do
    jobs =
      Repo.all(
        from(job in Job,
          where:
            job.work_item_id == ^work_item_id and job.kind == :agent and job.status == :queued and
              job.repository_id not in ^retained_repository_ids,
          lock: "FOR UPDATE"
        )
      )

    Enum.reduce(jobs, summary, fn job, acc ->
      update_job(job, %{status: :canceled, completed_at: now, last_error: reason})
      Map.update!(acc, :jobs_canceled, &(&1 + 1))
    end)
  end

  defp agent_payload(project, config, issue, repository, base_sha) do
    %{
      "prompt" => agent_prompt(issue),
      "workspaceKey" => workspace_key(project, issue, repository),
      "branch" => feature_branch(issue),
      "baseSha" => base_sha,
      "pull_request" => pull_request_payload(issue),
      "codex" =>
        compact_map(%{
          "networkAccess" => config.network_access,
          "model" => config.model,
          "reasoningEffort" => config.reasoning_effort
        }),
      "linear" =>
        compact_map(%{
          "issueId" => issue.id,
          "identifier" => issue.identifier,
          "url" => Map.get(issue, :url),
          "updatedAt" => Map.get(issue, :updated_at)
        }),
      "routing" => %{
        "repository" => repository.full_name,
        "sourceProject" => Map.get(issue, :project, %{})
      }
    }
  end

  defp pull_request_payload(issue) do
    title = bounded_utf8("#{issue.identifier}: #{issue.title}", 256)

    body =
      [
        "Automated draft for Linear issue #{issue.identifier}: #{bounded_utf8(issue.title, 1_000)}.",
        linear_issue_link(Map.get(issue, :url)),
        "Merging remains blocked until the owner approves it in the authenticated Symphony dashboard."
      ]
      |> Enum.reject(&is_nil/1)
      |> Enum.join("\n\n")

    %{"title" => title, "body" => bounded_utf8(body, 4_000)}
  end

  defp linear_issue_link(url) when is_binary(url), do: "Linear: #{url}"
  defp linear_issue_link(_url), do: nil

  defp agent_prompt(issue) do
    description = Map.get(issue, :description) || "No description was provided."

    """
    Work on Linear issue #{issue.identifier}: #{issue.title}

    #{description}

    Work only in the assigned repository workspace and codex/* branch. Do not merge, deploy,
    perform destructive operations outside the disposable workspace, or add/change/delete secrets.
    Stop and request explicit operator approval if any such action is required.
    """
    |> String.trim()
  end

  defp feature_branch(issue) do
    slug = issue.identifier |> safe_slug() |> String.slice(0, 180)
    "codex/#{slug}"
  end

  defp workspace_key(project, issue, repository) do
    digest = :crypto.hash(:sha256, "#{issue.id}:#{repository.id}") |> Base.encode16(case: :lower) |> String.slice(0, 12)

    prefix =
      "#{project.slug}-#{issue.identifier}-#{repository.full_name}"
      |> safe_slug()
      |> String.slice(0, 100)

    "#{prefix}-#{digest}"
  end

  defp safe_slug(value) do
    value
    |> String.downcase()
    |> String.replace(~r/[^a-z0-9._-]+/u, "-")
    |> String.trim("-.")
    |> case do
      "" -> "work"
      slug -> slug
    end
  end

  defp bounded_utf8(value, maximum_bytes) do
    value
    |> String.graphemes()
    |> Enum.reduce_while({[], 0}, fn grapheme, {acc, size} ->
      next_size = size + byte_size(grapheme)

      if next_size <= maximum_bytes do
        {:cont, {[grapheme | acc], next_size}}
      else
        {:halt, {acc, size}}
      end
    end)
    |> elem(0)
    |> Enum.reverse()
    |> IO.iodata_to_binary()
  end

  defp compact_map(map), do: Map.reject(map, fn {_key, value} -> is_nil(value) end)

  defp empty_summary do
    %{work_items: 0, jobs_created: 0, jobs_updated: 0, jobs_canceled: 0, jobs_deferred: 0}
  end
end
