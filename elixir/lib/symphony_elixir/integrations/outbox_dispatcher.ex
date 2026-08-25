defmodule SymphonyElixir.Integrations.OutboxDispatcher do
  @moduledoc """
  Delivers destination-specific integration work from PostgreSQL. Domain events
  are first expanded transactionally into idempotently keyed child events so an
  unavailable notification service can never change a job outcome. Provider
  deliveries are intentionally at-least-once: the renewable lease prevents
  concurrent healthy attempts, but a remote side effect followed by a lost
  response can still cause a later delivery retry.
  """

  use GenServer

  import Ecto.Query

  require Logger

  alias SymphonyElixir.ControlPlane.ApprovalRequest
  alias SymphonyElixir.ControlPlane.Job
  alias SymphonyElixir.ControlPlane.Message
  alias SymphonyElixir.ControlPlane.Outbox
  alias SymphonyElixir.ControlPlane.OutboxEvent
  alias SymphonyElixir.ControlPlane.PullRequestTracking
  alias SymphonyElixir.ControlPlane.Run
  alias SymphonyElixir.ControlPlane.SystemState
  alias SymphonyElixir.GitHubApp.Client, as: GitHubClient
  alias SymphonyElixir.Integrations
  alias SymphonyElixir.Linear.ControlPlaneClient, as: LinearClient
  alias SymphonyElixir.Repo
  alias SymphonyElixir.Slack.Client, as: SlackClient

  @poll_interval_ms 2_000
  @lease_ms 90_000
  @lease_renew_interval_ms 30_000
  @dispatch_timeout_ms 360_000
  @minimum_lease_ms 50
  @maximum_lease_ms 120_000
  @maximum_dispatch_timeout_ms 600_000
  @maximum_poll_interval_ms 300_000
  @maximum_worker_id_bytes 255

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @impl true
  def init(opts) do
    state = %{
      worker_id: Keyword.get(opts, :worker_id, default_worker_id()),
      poll_interval_ms: Keyword.get(opts, :poll_interval_ms, @poll_interval_ms),
      lease_ms: Keyword.get(opts, :lease_ms, @lease_ms),
      lease_renew_interval_ms: Keyword.get(opts, :lease_renew_interval_ms, @lease_renew_interval_ms),
      dispatch_timeout_ms: Keyword.get(opts, :dispatch_timeout_ms, @dispatch_timeout_ms),
      dispatch_fun: Keyword.get(opts, :dispatch_fun, &dispatch/1),
      provider_gate_fun: Keyword.get(opts, :provider_gate_fun, &SystemState.provider_calls_allowed/0)
    }

    case validate_state(state) do
      :ok ->
        send(self(), :poll)
        {:ok, state}

      {:error, reason} ->
        {:stop, reason}
    end
  end

  @impl true
  def handle_info(:poll, state) do
    provider_gate_fun =
      Map.get(state, :provider_gate_fun, &SystemState.provider_calls_allowed/0)

    delay =
      case provider_gate_fun.() do
        :ok ->
          claim_and_deliver(state)

        {:error, reason} ->
          Logger.debug("Integration outbox paused: #{error_code(reason)}")
          state.poll_interval_ms

        _invalid_gate_result ->
          Logger.warning("Integration outbox gate failed: invalid_provider_gate_result")
          state.poll_interval_ms
      end

    Process.send_after(self(), :poll, delay)
    {:noreply, state}
  end

  defp claim_and_deliver(state) do
    case Outbox.claim(state.worker_id, claim_opts(state)) do
      {:ok, event} ->
        deliver(event, state)
        0

      {:error, :empty} ->
        state.poll_interval_ms

      {:error, reason} ->
        Logger.warning("Integration outbox claim failed: #{error_code(reason)}")
        state.poll_interval_ms
    end
  end

  defp deliver(%OutboxEvent{} = event, state) do
    outcome =
      try do
        if provider_delivery?(event) do
          dispatch_provider_with_lease(event, state)
        else
          event
          |> safely_dispatch(state)
          |> complete_dispatch(event)
        end
      rescue
        _error -> {:error, :integration_dispatch_failed}
      catch
        _kind, _reason -> {:error, :integration_dispatch_failed}
      end

    case outcome do
      :ok ->
        :ok

      {:error, reason} ->
        fail_delivery(event, reason)
    end
  end

  defp dispatch_provider_with_lease(event, state) do
    started_at = monotonic_milliseconds()

    case provider_wait_budget(event, state) do
      {:ok, remaining_ms} when remaining_ms > 0 ->
        task = Task.async(fn -> safely_dispatch(event, state) end)
        await_provider(task, event, state, started_at, remaining_ms)

      {:ok, _expired} ->
        {:error, :outbox_dispatch_deadline_exceeded}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp provider_wait_budget(event, state) do
    test_now = Map.get(state, :test_now)

    case Repo.transaction(fn ->
           now = SystemState.transaction_timestamp!(test_now)
           DateTime.diff(event.dispatch_deadline_at, now, :millisecond)
         end) do
      {:ok, remaining_ms} -> {:ok, remaining_ms}
      {:error, reason} -> {:error, reason}
    end
  end

  defp await_provider(task, event, state, started_at, budget_ms) do
    remaining_ms = budget_ms - (monotonic_milliseconds() - started_at)
    await_provider(task, event, state, started_at, budget_ms, remaining_ms)
  end

  defp await_provider(task, _event, _state, _started_at, _budget_ms, remaining_ms)
       when remaining_ms <= 0 do
    Task.shutdown(task, :brutal_kill)
    {:error, :outbox_dispatch_deadline_exceeded}
  end

  defp await_provider(task, event, state, started_at, budget_ms, remaining_ms) do
    task
    |> Task.yield(min(renew_interval_ms(state), remaining_ms))
    |> handle_provider_yield(task, event, state, started_at, budget_ms)
  end

  defp handle_provider_yield({:ok, result}, _task, event, _state, _started_at, _budget_ms),
    do: complete_dispatch(result, event)

  defp handle_provider_yield(
         {:exit, _reason},
         _task,
         _event,
         _state,
         _started_at,
         _budget_ms
       ),
       do: {:error, :integration_dispatch_failed}

  defp handle_provider_yield(nil, task, event, state, started_at, budget_ms) do
    case Outbox.renew(event, claim_opts(state)) do
      :ok ->
        await_provider(task, event, state, started_at, budget_ms)

      {:error, reason} ->
        Task.shutdown(task, :brutal_kill)
        {:error, reason}
    end
  end

  defp complete_dispatch(result, event) do
    case result do
      {:ok, children, transaction_fun} ->
        Outbox.complete_with(event, children, transaction_fun)

      {:ok, children} ->
        Outbox.complete(event, children)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp safely_dispatch(event, state) do
    dispatch_fun = Map.get(state, :dispatch_fun, &dispatch/1)

    try do
      dispatch_fun.(event)
    rescue
      _error -> {:error, :integration_dispatch_failed}
    catch
      _kind, _reason -> {:error, :integration_dispatch_failed}
    end
  end

  defp provider_delivery?(%OutboxEvent{topic: topic}),
    do: topic in ["integration.github", "integration.linear", "integration.slack"]

  defp claim_opts(state) do
    [
      lease_ms: Map.get(state, :lease_ms, @lease_ms),
      dispatch_timeout_ms: Map.get(state, :dispatch_timeout_ms, @dispatch_timeout_ms)
    ]
  end

  defp renew_interval_ms(state) do
    state
    |> Map.get(:lease_renew_interval_ms, @lease_renew_interval_ms)
    |> max(1)
  end

  defp monotonic_milliseconds, do: System.monotonic_time(:millisecond)

  defp validate_state(state) do
    valid? =
      valid_worker_id?(state.worker_id) and valid_poll_interval?(state.poll_interval_ms) and
        valid_lease?(state.lease_ms, state.lease_renew_interval_ms) and
        valid_dispatch_timeout?(state.dispatch_timeout_ms, state.lease_ms) and
        is_function(state.dispatch_fun, 1) and is_function(state.provider_gate_fun, 0)

    if valid?, do: :ok, else: {:error, :invalid_outbox_dispatcher_options}
  end

  defp valid_worker_id?(worker_id) do
    is_binary(worker_id) and String.trim(worker_id) != "" and
      byte_size(worker_id) in 1..@maximum_worker_id_bytes
  end

  defp valid_poll_interval?(poll_interval_ms) do
    is_integer(poll_interval_ms) and poll_interval_ms in 0..@maximum_poll_interval_ms
  end

  defp valid_lease?(lease_ms, renew_interval_ms) do
    is_integer(lease_ms) and lease_ms in @minimum_lease_ms..@maximum_lease_ms and
      is_integer(renew_interval_ms) and renew_interval_ms > 0 and
      renew_interval_ms <= div(lease_ms, 2)
  end

  defp valid_dispatch_timeout?(dispatch_timeout_ms, lease_ms) do
    is_integer(dispatch_timeout_ms) and dispatch_timeout_ms >= lease_ms and
      dispatch_timeout_ms <= @maximum_dispatch_timeout_ms
  end

  defp fail_delivery(event, reason) do
    code = error_atom(reason)

    Logger.warning("Integration delivery failed event_id=#{event.id} type=#{event.event_type}: #{code}")

    failure_result =
      try do
        Outbox.fail(event, code)
      rescue
        _error -> {:error, :outbox_failure_update_failed}
      catch
        _kind, _reason -> {:error, :outbox_failure_update_failed}
      end

    case failure_result do
      :ok ->
        :ok

      {:error, failure} ->
        Logger.warning("Integration outbox failure update failed event_id=#{event.id}: #{error_code(failure)}")
    end
  end

  defp dispatch(%OutboxEvent{topic: "control_plane.approvals", event_type: "approval.requested"} = event) do
    {:ok, approval_requested_children(event)}
  end

  defp dispatch(%OutboxEvent{topic: "control_plane.jobs", event_type: "job.failed"} = event) do
    {:ok, failed_job_children(event)}
  end

  defp dispatch(%OutboxEvent{topic: "control_plane.jobs", event_type: "job.succeeded"} = event) do
    {:ok, succeeded_job_children(event)}
  end

  defp dispatch(%OutboxEvent{topic: "control_plane.jobs", event_type: event_type} = event)
       when event_type in ["job.blocked", "job.reconciliation_required"] do
    {:ok, blocked_job_children(event)}
  end

  defp dispatch(%OutboxEvent{topic: "coordination.messages", event_type: "message.created"} = event) do
    {:ok, coordination_message_children(event)}
  end

  defp dispatch(%OutboxEvent{topic: "integration.slack"} = event), do: deliver_slack(event)

  defp dispatch(%OutboxEvent{topic: "integration.github", event_type: "github.draft_pr"} = event),
    do: deliver_github(event)

  defp dispatch(%OutboxEvent{topic: "integration.linear", event_type: "linear.comment"} = event),
    do: deliver_linear(event)

  defp dispatch(%OutboxEvent{topic: "control_plane.jobs", event_type: event_type})
       when event_type in ["job.enqueued", "job.claimed", "job.canceled"],
       do: {:ok, []}

  defp dispatch(%OutboxEvent{topic: "control_plane.approvals", event_type: event_type})
       when event_type in ["approval.approved", "approval.rejected"],
       do: {:ok, []}

  defp dispatch(%OutboxEvent{topic: "control_plane.manual", event_type: event_type})
       when event_type in [
              "manual_reservation.created",
              "manual_reservation.adopted",
              "manual_handoff.completed",
              "manual_reservation.released",
              "manual_reservation.canceled"
            ],
       do: {:ok, []}

  defp dispatch(%OutboxEvent{}), do: {:error, :unsupported_outbox_event}

  defp approval_requested_children(event) do
    approval =
      Repo.get!(ApprovalRequest, event.aggregate_id)
      |> Repo.preload(job: [:work_item, :repository])

    job = approval.job

    [
      child(event, "integration.slack", "slack.approval_requested", "slack", %{
        "notification_type" => "approval_requested",
        "title" => work_item_title(job),
        "summary" => "#{approval.action} requires owner approval for input #{short_digest(approval.input_digest)}",
        "dashboard_url" => Integrations.dashboard_url("control-plane")
      })
    ]
  end

  defp failed_job_children(event) do
    job = load_job(event.aggregate_id)
    summary = bounded_summary(job.last_error || "The worker reported a failed job")

    [
      child(event, "integration.slack", "slack.job_failed", "slack", %{
        "notification_type" => "job_failed",
        "title" => work_item_title(job),
        "summary" => summary,
        "dashboard_url" => Integrations.dashboard_url("control-plane"),
        "resource_url" => safe_resource_url(job.work_item.url)
      }),
      linear_comment_child(event, job, "Symphony job failed: #{summary}")
    ]
  end

  defp blocked_job_children(event) do
    job = load_job(event.aggregate_id)

    [
      child(event, "integration.slack", "slack.job_blocked", "slack", %{
        "notification_type" => "job_blocked",
        "title" => work_item_title(job),
        "summary" => "Job is blocked and requires operator attention",
        "dashboard_url" => Integrations.dashboard_url("control-plane"),
        "resource_url" => safe_resource_url(job.work_item.url)
      })
    ]
  end

  defp succeeded_job_children(event) do
    job = load_job(event.aggregate_id)

    if github_pull_request?(job) do
      [
        child(event, "integration.github", "github.draft_pr", "github", %{
          "job_id" => job.id,
          "run_id" => event.payload["run_id"]
        })
      ]
    else
      [linear_comment_child(event, job, "Symphony job completed successfully.")]
    end
  end

  defp coordination_message_children(event) do
    message =
      Repo.get!(Message, event.aggregate_id)
      |> Repo.preload(job: :work_item)

    if message.recipient == "operator" and message.kind == :question do
      [
        child(event, "integration.slack", "slack.worker_question", "slack", %{
          "notification_type" => "job_blocked",
          "title" => work_item_title(message.job),
          "summary" => bounded_summary("Worker question: #{message.body}"),
          "dashboard_url" => Integrations.dashboard_url("control-plane")
        })
      ]
    else
      []
    end
  end

  defp deliver_slack(event) do
    payload = event.payload

    with {:ok, type} <- slack_type(payload["notification_type"]),
         {:ok, client} <- Integrations.slack_client(),
         :ok <-
           SlackClient.deliver(client, type, %{
             title: payload["title"],
             summary: payload["summary"],
             dashboard_url: payload["dashboard_url"],
             resource_url: payload["resource_url"],
             delivery_id: event.id
           }) do
      {:ok, []}
    end
  end

  defp deliver_github(event) do
    job = load_job(event.payload["job_id"] || event.aggregate_id)
    pull_request = map_value(job.payload, "pull_request", %{})
    head_branch = map_value(job.payload, "branch")
    base_branch = job.repository.default_branch

    attrs = %{
      head: head_branch,
      base: base_branch,
      title: map_value(pull_request, "title", work_item_title(job)),
      body: map_value(pull_request, "body", default_pull_request_body(job))
    }

    with {:ok, head_sha} <- completed_head_sha(job.id, event.payload["run_id"]),
         {:ok, client} <- Integrations.github_client(),
         {:ok, response} <-
           GitHubClient.create_or_update_draft_pull_request(
             client,
             job.repository.full_name,
             job.repository.github_repository_id,
             attrs,
             head_sha
           ),
         {:ok, snapshot} <-
           GitHubClient.created_pull_request_snapshot(
             response,
             job.repository.full_name,
             job.repository.github_repository_id,
             head_branch,
             base_branch,
             head_sha
           ) do
      children = [
        child(event, "integration.slack", "slack.draft_pr_ready", "slack", %{
          "notification_type" => "draft_pr_ready",
          "title" => work_item_title(job),
          "summary" => "Draft pull request is ready for owner review",
          "dashboard_url" => Integrations.dashboard_url("control-plane"),
          "resource_url" => snapshot.url
        }),
        linear_comment_child(
          event,
          job,
          "Symphony created a draft pull request: #{snapshot.url}"
        )
      ]

      {:ok, children, fn -> PullRequestTracking.persist_created!(job, snapshot) end}
    end
  end

  defp deliver_linear(event) do
    with {:ok, client} <- Integrations.linear_client(),
         {:ok, _comment_id} <-
           LinearClient.create_comment(
             client,
             event.payload["issue_id"],
             event.payload["body"] <> "\n\n<!-- #{event.idempotency_key} -->"
           ) do
      {:ok, []}
    end
  end

  defp load_job(job_id) do
    Repo.get!(Job, job_id) |> Repo.preload([:work_item, :repository, :assigned_worker])
  end

  defp child(parent, topic, event_type, suffix, payload) do
    %{
      aggregate_type: parent.aggregate_type,
      aggregate_id: parent.aggregate_id,
      topic: topic,
      event_type: event_type,
      idempotency_key: "#{parent.idempotency_key}:#{suffix}",
      payload: without_nil_values(payload)
    }
  end

  defp linear_comment_child(parent, job, body) do
    child(parent, "integration.linear", "linear.comment", "linear", %{
      "issue_id" => job.work_item.external_id,
      "body" => bounded_summary(body)
    })
  end

  defp github_pull_request?(job) do
    job.kind == :agent and is_map(map_value(job.payload, "pull_request")) and
      is_binary(map_value(job.payload, "branch"))
  end

  defp slack_type("approval_requested"), do: {:ok, :approval_requested}
  defp slack_type("job_blocked"), do: {:ok, :job_blocked}
  defp slack_type("job_failed"), do: {:ok, :job_failed}
  defp slack_type("draft_pr_ready"), do: {:ok, :draft_pr_ready}
  defp slack_type("pr_checks_failed"), do: {:ok, :pr_checks_failed}
  defp slack_type("pr_checks_succeeded"), do: {:ok, :pr_checks_succeeded}
  defp slack_type(_type), do: {:error, :unsupported_slack_event}

  defp completed_head_sha(job_id, run_id) do
    query =
      from(run in Run,
        where: run.job_id == ^job_id and run.status == :succeeded,
        order_by: [desc: run.finished_at, desc: run.inserted_at],
        limit: 1
      )

    query =
      if is_binary(run_id),
        do: where(query, [run], run.id == ^run_id),
        else: query

    case Repo.one(query) do
      %Run{metadata: %{"head_sha" => sha}} when is_binary(sha) -> {:ok, sha}
      _run -> {:error, :missing_completed_head_sha}
    end
  end

  defp work_item_title(%{work_item: %{identifier: identifier, title: title}}),
    do: "#{identifier}: #{title}"

  defp work_item_title(_job), do: "Symphony job"

  defp default_pull_request_body(job) do
    "Automated draft for #{work_item_title(job)}.\n\nMerge remains owner-approved."
  end

  defp safe_resource_url(value) when is_binary(value), do: value
  defp safe_resource_url(_value), do: nil

  defp short_digest(value) when is_binary(value), do: String.slice(value, 0, 16)
  defp short_digest(_value), do: "unknown"

  defp bounded_summary(value) when is_binary(value), do: String.slice(value, 0, 1_000)
  defp bounded_summary(_value), do: "Symphony integration update"

  defp map_value(map, key, default \\ nil)

  defp map_value(map, key, default) when is_map(map) do
    Map.get(map, key, Map.get(map, String.to_existing_atom(key), default))
  rescue
    ArgumentError -> Map.get(map, key, default)
  end

  defp map_value(_map, _key, default), do: default

  defp without_nil_values(map), do: Map.reject(map, fn {_key, value} -> is_nil(value) end)

  defp error_atom(reason) when is_atom(reason), do: reason
  defp error_atom({reason, _detail}) when is_atom(reason), do: reason
  defp error_atom(_reason), do: :integration_delivery_failed

  defp error_code(reason), do: reason |> error_atom() |> Atom.to_string()

  defp default_worker_id do
    "#{node()}:#{System.unique_integer([:positive, :monotonic])}"
  end
end
