defmodule SymphonyElixir.ControlPlane.PullRequestTrackingTest do
  use SymphonyElixir.DataCase, async: true

  alias Ecto.Adapters.SQL
  alias SymphonyElixir.ControlPlane
  alias SymphonyElixir.ControlPlane.Job
  alias SymphonyElixir.ControlPlane.Outbox
  alias SymphonyElixir.ControlPlane.OutboxEvent
  alias SymphonyElixir.ControlPlane.PullRequestProjection
  alias SymphonyElixir.ControlPlane.PullRequestTracking
  alias SymphonyElixir.ControlPlane.Snapshot
  alias SymphonyElixir.GitHubApp.Client.InstallationToken
  alias SymphonyElixir.GitHubApp.Client.PullRequestSnapshot
  alias SymphonyElixir.GitHubApp.PullRequestPoller

  test "draft projection persistence is atomic with outbox completion" do
    graph = fixture_graph()
    snapshot = snapshot(graph)
    event = processing_event(graph.job.id)
    before_persistence = database_clock!()

    assert :ok =
             Outbox.complete_with(event, [], fn ->
               PullRequestTracking.persist_created!(graph.job, snapshot)
             end)

    after_persistence = database_clock!()
    projection = Repo.get_by!(PullRequestProjection, job_id: graph.job.id)
    assert projection.repository_id == graph.repository.id
    assert projection.number == snapshot.number
    assert projection.url == snapshot.url
    assert projection.head_sha == snapshot.head_sha
    assert projection.check_state == :unknown
    assert between?(projection.next_reconcile_at, before_persistence, after_persistence)
    assert Repo.get!(OutboxEvent, event.id).status == :delivered

    assert {:ok, dashboard_snapshot} = Snapshot.load()
    assert Enum.any?(dashboard_snapshot.pull_requests, &(&1.id == projection.id))

    rollback_graph = fixture_graph()
    rollback_event = processing_event(rollback_graph.job.id)

    assert {:error, :forced_rollback} =
             Outbox.complete_with(rollback_event, [], fn ->
               PullRequestTracking.persist_created!(
                 rollback_graph.job,
                 snapshot(rollback_graph)
               )

               {:error, :forced_rollback}
             end)

    refute Repo.get_by(PullRequestProjection, job_id: rollback_graph.job.id)
    assert Repo.get!(OutboxEvent, rollback_event.id).status == :processing
  end

  test "projection seed and durable claim use PostgreSQL-authoritative time" do
    graph = fixture_graph()
    coordinator_past = DateTime.add(database_clock!(), -86_400, :second)
    before_seed = database_clock!()

    assert {:ok, projection} =
             Repo.transaction(fn ->
               PullRequestTracking.persist_created!(
                 graph.job,
                 snapshot(graph),
                 coordinator_past
               )
             end)

    after_seed = database_clock!()
    assert between?(projection.next_reconcile_at, before_seed, after_seed)

    assert {:ok, []} = PullRequestTracking.claim_due(coordinator_past, 1, 120)

    database_future = DateTime.add(after_seed, 86_400, :second)
    assert {:ok, [claimed]} = PullRequestTracking.claim_due(database_future, 1, 120)
    assert claimed.id == projection.id
    assert claimed.next_reconcile_at == DateTime.add(database_future, 120, :second)
  end

  test "success and error persistence obtain fresh database time after provider I/O" do
    first = fixture_graph()
    second = fixture_graph(project: first.project, repository: first.repository)
    first_projection = persist_projection(first)
    second_projection = persist_projection(second)
    parent = self()

    token = %InstallationToken{
      token: "tracking-fresh-database-time-token",
      expires_at: "2099-08-24T13:00:00Z",
      repository_id: first.repository.github_repository_id,
      repository_full_name: first.repository.full_name,
      permissions: %{
        "checks" => "read",
        "pull_requests" => "read",
        "statuses" => "read"
      }
    }

    assert {:ok, %{claimed: 2, reconciled: 1, failed: 1}} =
             PullRequestPoller.reconcile_once(
               batch_size: 10,
               claim_seconds: 120,
               reconcile_seconds: 30,
               poll_interval_ms: 30_000,
               initial_delay_ms: 0,
               client_fun: fn -> {:ok, :client} end,
               token_fun: fn _client, _full_name, _repository_id -> {:ok, token} end,
               status_fun: fn _, _, _, _, number, _, _ ->
                 provider_finished_at = database_clock!()
                 send(parent, {:provider_finished, number, provider_finished_at})

                 if number == first_projection.number do
                   {:ok, %{snapshot(first) | check_state: :pending}}
                 else
                   {:error, :github_request_failed}
                 end
               end
             )

    assert_receive {:provider_finished, first_number, first_provider_finished_at}
    assert first_number == first_projection.number
    assert_receive {:provider_finished, second_number, second_provider_finished_at}
    assert second_number == second_projection.number

    reconciled = Repo.get!(PullRequestProjection, first_projection.id)
    failed = Repo.get!(PullRequestProjection, second_projection.id)

    assert DateTime.compare(reconciled.last_reconciled_at, first_provider_finished_at) in [:eq, :gt]
    assert DateTime.compare(failed.last_reconciled_at, second_provider_finished_at) in [:eq, :gt]
    assert failed.last_reconcile_error == "github_request_failed"
  end

  test "terminal check transitions emit idempotent Slack events without changing the job" do
    graph = fixture_graph()
    projection = persist_projection(graph)
    succeeded = %{snapshot(graph) | check_state: :success, review_state: :approved}
    reconciled_at = DateTime.add(graph.now, 1, :second)

    assert {:ok, updated} =
             PullRequestTracking.record_success(projection.id, succeeded, reconciled_at, 30)

    assert updated.check_state == :success
    assert updated.review_state == :approved
    assert updated.last_reconcile_error == nil
    assert updated.last_reconciled_at == reconciled_at
    assert updated.next_reconcile_at == DateTime.add(reconciled_at, 30, :second)

    success_key =
      "pull_request:#{projection.id}:head:#{succeeded.head_sha}:checks:success"

    success_event = Repo.get_by!(OutboxEvent, idempotency_key: success_key)
    assert success_event.topic == "integration.slack"
    assert success_event.payload["notification_type"] == "pr_checks_succeeded"
    assert success_event.payload["resource_url"] == succeeded.url

    assert {:ok, _same} =
             PullRequestTracking.record_success(
               projection.id,
               succeeded,
               DateTime.add(reconciled_at, 1, :second),
               30
             )

    assert Repo.aggregate(
             from(event in OutboxEvent, where: event.idempotency_key == ^success_key),
             :count
           ) == 1

    failed = %{succeeded | check_state: :failure}

    assert {:ok, _failed} =
             PullRequestTracking.record_success(
               projection.id,
               failed,
               DateTime.add(reconciled_at, 2, :second),
               30
             )

    failure_key =
      "pull_request:#{projection.id}:head:#{failed.head_sha}:checks:failure"

    assert Repo.get_by!(OutboxEvent, idempotency_key: failure_key).payload[
             "notification_type"
           ] == "pr_checks_failed"

    assert Repo.get!(Job, graph.job.id).status == :succeeded
  end

  test "one bounded cycle mints one memory-only token per repository for multiple PRs" do
    first = fixture_graph()
    second = fixture_graph(project: first.project, repository: first.repository)
    first_projection = persist_projection(first)
    second_projection = persist_projection(second)
    parent = self()

    token = %InstallationToken{
      token: "tracking-secret-value-12345",
      expires_at: "2099-08-24T13:00:00Z",
      repository_id: first.repository.github_repository_id,
      repository_full_name: first.repository.full_name,
      permissions: %{
        "checks" => "read",
        "pull_requests" => "read",
        "statuses" => "read"
      }
    }

    refute inspect(token) =~ "tracking-secret-value-12345"

    status_by_number = %{
      first_projection.number => %{snapshot(first) | check_state: :pending, review_state: :none},
      second_projection.number => %{snapshot(second) | check_state: :pending, review_state: :none}
    }

    now = DateTime.add(first.now, 1, :second)

    assert {:ok, %{claimed: 2, reconciled: 2, failed: 0}} =
             PullRequestPoller.reconcile_once(
               batch_size: 10,
               claim_seconds: 120,
               reconcile_seconds: 30,
               poll_interval_ms: 30_000,
               initial_delay_ms: 0,
               now: now,
               client_fun: fn -> {:ok, :client} end,
               token_fun: fn client, full_name, repository_id ->
                 send(parent, {:token, client, full_name, repository_id})
                 {:ok, token}
               end,
               status_fun: fn client, received_token, full_name, repository_id, number, head_branch, base_branch ->
                 send(
                   parent,
                   {:status, client, received_token, full_name, repository_id, number, head_branch, base_branch}
                 )

                 {:ok, Map.fetch!(status_by_number, number)}
               end
             )

    assert_receive {:token, :client, full_name, repository_id}
    assert full_name == first.repository.full_name
    assert repository_id == first.repository.github_repository_id
    refute_receive {:token, _, _, _}
    assert_receive {:status, :client, ^token, _, _, _, _, _}
    assert_receive {:status, :client, ^token, _, _, _, _, _}

    assert Repo.get!(PullRequestProjection, first_projection.id).check_state == :pending
    assert Repo.get!(PullRequestProjection, second_projection.id).check_state == :pending
  end

  test "failed reconciliation persists only a fixed code and bounded backoff" do
    graph = fixture_graph()
    projection = persist_projection(graph)
    now = DateTime.add(graph.now, 1, :second)

    assert {:ok, %{claimed: 1, reconciled: 0, failed: 1}} =
             PullRequestPoller.reconcile_once(
               batch_size: 1,
               claim_seconds: 120,
               reconcile_seconds: 30,
               poll_interval_ms: 30_000,
               initial_delay_ms: 0,
               now: now,
               client_fun: fn -> {:ok, :client} end,
               token_fun: fn _client, _full_name, _repository_id ->
                 {:error, {:github_status, 403, %{"message" => "sensitive response"}}}
               end,
               status_fun: fn _, _, _, _, _, _, _ -> flunk("status call must not run") end
             )

    failed = Repo.get!(PullRequestProjection, projection.id)
    assert failed.last_reconcile_error == "github_status_error"
    refute inspect(failed) =~ "sensitive response"
    assert failed.last_reconciled_at == now
    assert DateTime.diff(failed.next_reconcile_at, now, :second) == 60
    assert failed.reconcile_attempt_count == 1
  end

  test "rejects poll cycles above the fixed batch bound" do
    assert {:error, :invalid_pull_request_poller_options} =
             PullRequestPoller.reconcile_once(batch_size: 51)
  end

  defp fixture_graph(opts \\ []) do
    suffix = System.unique_integer([:positive])
    now = DateTime.utc_now()

    project =
      Keyword.get_lazy(opts, :project, fn ->
        {:ok, project} =
          ControlPlane.create_project(%{
            name: "Route Planner #{suffix}",
            slug: "route-planner-#{suffix}"
          })

        project
      end)

    repository =
      Keyword.get_lazy(opts, :repository, fn ->
        {:ok, repository} =
          ControlPlane.create_repository(%{
            project_id: project.id,
            provider: :github,
            full_name: "example/route-planner-#{suffix}",
            github_repository_id: suffix,
            clone_url: "https://github.com/example/route-planner-#{suffix}.git",
            default_branch: "main"
          })

        repository
      end)

    {:ok, work_item} =
      ControlPlane.create_work_item(%{
        project_id: project.id,
        tracker_kind: :linear,
        external_id: "external-#{suffix}",
        identifier: "RP-#{suffix}",
        title: "Pilot task",
        state: "Todo"
      })

    {:ok, job} =
      ControlPlane.enqueue_job(%{
        work_item_id: work_item.id,
        repository_id: repository.id,
        kind: :agent,
        payload: %{
          "branch" => "codex/rp-#{suffix}",
          "base_sha" => String.duplicate("b", 40),
          "pull_request" => %{"title" => "RP-#{suffix}: Pilot task", "body" => "Draft"}
        }
      })

    job =
      job
      |> Job.changeset(%{status: :succeeded, completed_at: now})
      |> Repo.update!()
      |> Repo.preload([:repository, :work_item])

    %{
      suffix: suffix,
      now: now,
      project: project,
      repository: repository,
      work_item: work_item,
      job: job
    }
  end

  defp snapshot(graph) do
    head_sha =
      graph.suffix
      |> Integer.to_string(16)
      |> String.downcase()
      |> String.pad_leading(40, "a")
      |> String.slice(-40, 40)

    %PullRequestSnapshot{
      repository_id: graph.repository.github_repository_id,
      repository_full_name: graph.repository.full_name,
      number: graph.suffix,
      url: "https://github.com/#{graph.repository.full_name}/pull/#{graph.suffix}",
      head_branch: "codex/rp-#{graph.suffix}",
      head_sha: head_sha,
      base_branch: "main",
      draft: true,
      state: :open,
      check_state: :unknown,
      review_state: :unknown,
      check_run_count: 1,
      status_context_count: 1,
      review_count: 0,
      requested_review_count: 0
    }
  end

  defp persist_projection(graph) do
    {:ok, projection} =
      Repo.transaction(fn ->
        PullRequestTracking.persist_created!(graph.job, snapshot(graph))
      end)

    projection
  end

  defp processing_event(job_id) do
    locked_at = DateTime.utc_now()

    event =
      %OutboxEvent{}
      |> OutboxEvent.changeset(%{
        aggregate_type: "job",
        aggregate_id: job_id,
        topic: "integration.github",
        event_type: "github.draft_pr",
        idempotency_key: "job:#{job_id}:github",
        payload: %{"job_id" => job_id},
        status: :processing,
        locked_by: "test-dispatcher",
        locked_at: locked_at,
        lock_expires_at: DateTime.add(locked_at, 90, :second),
        dispatch_deadline_at: DateTime.add(locked_at, 360, :second),
        lock_system_fencing_epoch: 1,
        attempt_count: 1
      })
      |> Repo.insert!()

    event
  end

  defp database_clock! do
    assert {:ok, %{rows: [[%DateTime{} = now]]}} =
             SQL.query(Repo, "SELECT clock_timestamp()", [])

    now
  end

  defp between?(value, lower, upper) do
    DateTime.compare(value, lower) in [:eq, :gt] and
      DateTime.compare(value, upper) in [:eq, :lt]
  end
end
