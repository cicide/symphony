defmodule SymphonyElixir.ControlPlane.OutboxTest do
  use SymphonyElixir.DataCase, async: false

  import Ecto.Query
  import ExUnit.CaptureLog

  alias Ecto.Adapters.SQL
  alias SymphonyElixir.ControlPlane
  alias SymphonyElixir.ControlPlane.Outbox
  alias SymphonyElixir.ControlPlane.OutboxEvent
  alias SymphonyElixir.Integrations.OutboxDispatcher

  test "rejects a renewal interval that can outlive the configured lease" do
    assert {:stop, :invalid_outbox_dispatcher_options} =
             OutboxDispatcher.init(
               worker_id: "unsafe-renewal",
               poll_interval_ms: 1_000,
               lease_ms: 100,
               lease_renew_interval_ms: 51,
               dispatch_timeout_ms: 1_000,
               dispatch_fun: fn _event -> {:ok, []} end
             )

    refute_received :poll
  end

  test "provider wait budget uses PostgreSQL time instead of coordinator wall time" do
    aggregate_id = Ecto.UUID.generate()

    event =
      %OutboxEvent{}
      |> OutboxEvent.changeset(%{
        aggregate_type: "job",
        aggregate_id: aggregate_id,
        topic: "integration.slack",
        event_type: "slack.job_failed",
        idempotency_key: "job:#{aggregate_id}:database-wait-budget",
        payload: %{}
      })
      |> Repo.insert!()

    parent = self()

    assert {:ok, state} =
             OutboxDispatcher.init(
               name: nil,
               worker_id: "database-wait-budget",
               poll_interval_ms: 60_000,
               lease_ms: 100,
               lease_renew_interval_ms: 20,
               dispatch_timeout_ms: 1_000,
               dispatch_fun: fn _claimed_event ->
                 send(parent, :provider_called_with_expired_database_deadline)
                 {:ok, []}
               end
             )

    database_future = DateTime.add(database_clock!(), 86_400, :second)

    assert {:noreply, _state} =
             OutboxDispatcher.handle_info(:poll, Map.put(state, :test_now, database_future))

    refute_received :provider_called_with_expired_database_deadline
    failed_attempt = Repo.get!(OutboxEvent, event.id)
    assert failed_attempt.status == :pending
    assert failed_attempt.last_error == "outbox_dispatch_deadline_exceeded"
  end

  test "reconciliation-required jobs use the provider-gated blocked notification path" do
    job = job_fixture()

    from(event in OutboxEvent, where: event.aggregate_id == ^job.id)
    |> Repo.update_all(set: [status: :delivered, delivered_at: database_clock!()])

    parent =
      %OutboxEvent{}
      |> OutboxEvent.changeset(%{
        aggregate_type: "job",
        aggregate_id: job.id,
        topic: "control_plane.jobs",
        event_type: "job.reconciliation_required",
        idempotency_key: "job:#{job.id}:reconciliation-required",
        payload: %{}
      })
      |> Repo.insert!()

    assert {:noreply, _state} =
             OutboxDispatcher.handle_info(:poll, %{
               worker_id: "reconciliation-notification-test",
               poll_interval_ms: 60_000
             })

    assert Repo.get!(OutboxEvent, parent.id).status == :delivered

    child =
      Repo.get_by!(
        OutboxEvent,
        idempotency_key: "#{parent.idempotency_key}:slack"
      )

    assert child.status == :pending
    assert child.topic == "integration.slack"
    assert child.event_type == "slack.job_blocked"
    assert child.payload["notification_type"] == "job_blocked"
  end

  test "claims once and transactionally creates idempotent child deliveries" do
    parent_id = Ecto.UUID.generate()

    parent =
      %OutboxEvent{}
      |> OutboxEvent.changeset(%{
        aggregate_type: "job",
        aggregate_id: parent_id,
        topic: "control_plane.jobs",
        event_type: "job.failed",
        idempotency_key: "job:#{parent_id}:failed",
        payload: %{}
      })
      |> Repo.insert!()

    assert {:ok, claimed} = Outbox.claim("dispatcher-1")
    assert claimed.id == parent.id
    assert claimed.status == :processing
    assert claimed.attempt_count == 1
    assert DateTime.compare(claimed.locked_at, claimed.lock_expires_at) == :lt
    assert DateTime.compare(claimed.lock_expires_at, claimed.dispatch_deadline_at) == :lt
    assert {:error, :empty} = Outbox.claim("dispatcher-2")

    child = %{
      aggregate_type: "job",
      aggregate_id: parent_id,
      topic: "integration.slack",
      event_type: "slack.job_failed",
      idempotency_key: "#{parent.idempotency_key}:slack",
      payload: %{"notification_type" => "job_failed"}
    }

    assert :ok = Outbox.complete(claimed, [child, child])
    assert Repo.get!(OutboxEvent, parent.id).status == :delivered
    assert Repo.get_by!(OutboxEvent, idempotency_key: child.idempotency_key).status == :pending
  end

  test "claim and renewal timestamps come from PostgreSQL" do
    aggregate_id = Ecto.UUID.generate()

    %OutboxEvent{}
    |> OutboxEvent.changeset(%{
      aggregate_type: "job",
      aggregate_id: aggregate_id,
      topic: "control_plane.jobs",
      event_type: "job.database_clock",
      idempotency_key: "job:#{aggregate_id}:database-clock",
      payload: %{}
    })
    |> Repo.insert!()

    before_claim = database_clock!()

    assert {:ok, claimed} =
             Outbox.claim("database-clock-dispatcher",
               lease_ms: 1_000,
               dispatch_timeout_ms: 5_000
             )

    after_claim = database_clock!()
    assert between?(claimed.locked_at, before_claim, after_claim)
    assert claimed.lock_expires_at == DateTime.add(claimed.locked_at, 1_000, :millisecond)
    assert claimed.dispatch_deadline_at == DateTime.add(claimed.locked_at, 5_000, :millisecond)

    before_renewal = database_clock!()
    assert :ok = Outbox.renew(claimed, lease_ms: 1_500, dispatch_timeout_ms: 5_000)

    renewed = Repo.get!(OutboxEvent, claimed.id)
    renewal_time = DateTime.add(renewed.lock_expires_at, -1_500, :millisecond)
    after_renewal = database_clock!()
    assert between?(renewal_time, before_renewal, after_renewal)
  end

  test "divergent child idempotency collision rolls back parent completion" do
    aggregate_id = Ecto.UUID.generate()
    child_key = "job:#{aggregate_id}:collision"

    parent =
      %OutboxEvent{}
      |> OutboxEvent.changeset(%{
        aggregate_type: "job",
        aggregate_id: aggregate_id,
        topic: "control_plane.jobs",
        event_type: "job.failed",
        idempotency_key: "job:#{aggregate_id}:parent",
        payload: %{}
      })
      |> Repo.insert!()

    %OutboxEvent{}
    |> OutboxEvent.changeset(%{
      aggregate_type: "job",
      aggregate_id: aggregate_id,
      topic: "integration.slack",
      event_type: "slack.job_failed",
      idempotency_key: child_key,
      payload: %{"notification_type" => "different"},
      status: :delivered,
      delivered_at: DateTime.utc_now()
    })
    |> Repo.insert!()

    assert {:ok, claimed} = Outbox.claim("collision-dispatcher")
    assert claimed.id == parent.id

    conflicting_child = %{
      aggregate_type: "job",
      aggregate_id: aggregate_id,
      topic: "integration.slack",
      event_type: "slack.job_failed",
      idempotency_key: child_key,
      payload: %{"notification_type" => "job_failed"}
    }

    assert {:error, :outbox_child_idempotency_conflict} =
             Outbox.complete(claimed, [conflicting_child])

    assert Repo.get!(OutboxEvent, parent.id).status == :processing
  end

  test "rejects and never logs either accepted Slack webhook before outbox persistence" do
    for {host, index} <- Enum.with_index(["hooks.slack.com", "hooks.slack-gov.com"]) do
      webhook = "https://#{host}/services/T/B/secret"

      idempotency_key = "slack-webhook-rejection:#{index}:#{Ecto.UUID.generate()}"

      changeset =
        OutboxEvent.changeset(%OutboxEvent{}, %{
          aggregate_type: "job",
          aggregate_id: Ecto.UUID.generate(),
          topic: "integration.slack",
          event_type: "slack.job_failed",
          idempotency_key: idempotency_key,
          payload: %{"copied_value" => webhook}
        })

      log =
        capture_log([level: :debug], fn ->
          assert {:error, rejected} = Repo.insert(changeset)

          assert {"must not contain secret material at copied_value", _opts} = rejected.errors[:payload]
        end)

      refute log =~ webhook
      refute Repo.get_by(OutboxEvent, idempotency_key: idempotency_key)
    end
  end

  test "retries failures without persisting arbitrary error detail" do
    aggregate_id = Ecto.UUID.generate()

    event =
      %OutboxEvent{}
      |> OutboxEvent.changeset(%{
        aggregate_type: "job",
        aggregate_id: aggregate_id,
        topic: "integration.slack",
        event_type: "slack.job_failed",
        idempotency_key: "job:#{aggregate_id}:slack",
        payload: %{}
      })
      |> Repo.insert!()

    assert {:ok, claimed} = Outbox.claim("dispatcher")
    assert :ok = Outbox.fail(claimed, :slack_request_failed)

    retried = Repo.get!(OutboxEvent, event.id)
    assert retried.status == :pending
    assert retried.last_error == "slack_request_failed"
    assert retried.locked_by == nil
  end

  test "a stale dispatcher cannot complete or fail a reclaimed event" do
    aggregate_id = Ecto.UUID.generate()

    event =
      %OutboxEvent{}
      |> OutboxEvent.changeset(%{
        aggregate_type: "job",
        aggregate_id: aggregate_id,
        topic: "integration.slack",
        event_type: "slack.job_failed",
        idempotency_key: "job:#{aggregate_id}:stale-claim",
        payload: %{}
      })
      |> Repo.insert!()

    assert {:ok, stale_claim} = Outbox.claim("dispatcher-before-restart")

    expired_locked_at = DateTime.add(stale_claim.locked_at, -121, :second)

    stale_claim
    |> Ecto.Changeset.change(
      locked_at: expired_locked_at,
      lock_expires_at: DateTime.add(expired_locked_at, 90, :second)
    )
    |> Repo.update!()

    assert {:ok, current_claim} = Outbox.claim("dispatcher-after-restart")
    assert current_claim.id == event.id
    assert current_claim.attempt_count == stale_claim.attempt_count + 1

    assert {:error, :outbox_claim_lost} = Outbox.complete(stale_claim, [])
    assert {:error, :outbox_claim_lost} = Outbox.fail(stale_claim, :stale_failure)
    assert :ok = Outbox.complete(current_claim, [])
    assert Repo.get!(OutboxEvent, event.id).status == :delivered
  end

  test "a hard-crashed final attempt is terminalized and never reclaimed as attempt eleven" do
    aggregate_id = Ecto.UUID.generate()

    event =
      %OutboxEvent{}
      |> OutboxEvent.changeset(%{
        aggregate_type: "job",
        aggregate_id: aggregate_id,
        topic: "integration.slack",
        event_type: "slack.job_failed",
        idempotency_key: "job:#{aggregate_id}:final-crash",
        payload: %{},
        attempt_count: 9
      })
      |> Repo.insert!()

    assert {:ok, final_claim} = Outbox.claim("crashed-final-dispatcher")
    assert final_claim.attempt_count == 10

    expired_locked_at = DateTime.add(final_claim.locked_at, -121, :second)

    final_claim
    |> Ecto.Changeset.change(
      locked_at: expired_locked_at,
      lock_expires_at: DateTime.add(expired_locked_at, 90, :second)
    )
    |> Repo.update!()

    assert {:error, :empty} = Outbox.claim("must-not-create-attempt-eleven")

    failed = Repo.get!(OutboxEvent, event.id)
    assert failed.status == :failed
    assert failed.attempt_count == 10
    assert failed.last_error == "outbox_claim_abandoned"
    assert failed.locked_by == nil
    assert failed.lock_expires_at == nil
    assert failed.dispatch_deadline_at == nil
  end

  test "a paused provider renews through the bounded dispatch window without a second claim" do
    aggregate_id = Ecto.UUID.generate()
    parent = self()

    event =
      %OutboxEvent{}
      |> OutboxEvent.changeset(%{
        aggregate_type: "job",
        aggregate_id: aggregate_id,
        topic: "integration.slack",
        event_type: "slack.job_failed",
        idempotency_key: "job:#{aggregate_id}:paused-provider",
        payload: %{}
      })
      |> Repo.insert!()

    dispatch_fun = fn claimed_event ->
      send(parent, {:provider_paused, self(), claimed_event})

      receive do
        :release_provider -> {:ok, []}
      after
        5_000 -> {:error, :provider_test_timeout}
      end
    end

    dispatcher =
      start_supervised!(
        {OutboxDispatcher,
         name: SymphonyElixir.OutboxLeaseTestDispatcher,
         worker_id: "lease-holder",
         poll_interval_ms: 60_000,
         lease_ms: 100,
         lease_renew_interval_ms: 20,
         dispatch_timeout_ms: 1_500,
         dispatch_fun: dispatch_fun}
      )

    assert_receive {:provider_paused, provider, claimed}, 1_000
    assert claimed.id == event.id

    assert_eventually(fn ->
      current = Repo.get!(OutboxEvent, event.id)
      DateTime.compare(current.lock_expires_at, claimed.lock_expires_at) == :gt
    end)

    wait_until(fn ->
      DateTime.diff(claimed.dispatch_deadline_at, DateTime.utc_now(), :millisecond) <= 400
    end)

    assert Process.alive?(dispatcher)

    assert {:error, :empty} =
             Outbox.claim("competing-dispatcher",
               lease_ms: 100,
               dispatch_timeout_ms: 1_500
             )

    send(provider, :release_provider)

    assert_eventually(fn -> Repo.get!(OutboxEvent, event.id).status == :delivered end)
    assert Process.alive?(dispatcher)
  end

  test "a provider that exceeds its dispatch deadline is terminally failed without starving the dispatcher" do
    aggregate_id = Ecto.UUID.generate()
    parent = self()

    event =
      %OutboxEvent{}
      |> OutboxEvent.changeset(%{
        aggregate_type: "job",
        aggregate_id: aggregate_id,
        topic: "integration.linear",
        event_type: "linear.comment",
        idempotency_key: "job:#{aggregate_id}:provider-timeout",
        payload: %{},
        attempt_count: 9
      })
      |> Repo.insert!()

    dispatch_fun = fn claimed_event ->
      send(parent, {:provider_waiting_past_deadline, claimed_event.id})
      Process.sleep(:infinity)
    end

    dispatcher =
      start_supervised!(
        {OutboxDispatcher,
         name: SymphonyElixir.OutboxDeadlineTestDispatcher,
         worker_id: "deadline-holder",
         poll_interval_ms: 60_000,
         lease_ms: 50,
         lease_renew_interval_ms: 10,
         dispatch_timeout_ms: 100,
         dispatch_fun: dispatch_fun}
      )

    assert_receive {:provider_waiting_past_deadline, event_id}, 1_000
    assert event_id == event.id

    assert_eventually(fn ->
      failed = Repo.get!(OutboxEvent, event.id)
      failed.status == :failed and failed.last_error == "outbox_dispatch_deadline_exceeded"
    end)

    assert Process.alive?(dispatcher)
    assert {:error, :empty} = Outbox.claim("after-provider-timeout")
  end

  test "unknown outbox events fail closed instead of being silently delivered" do
    aggregate_id = Ecto.UUID.generate()

    event =
      %OutboxEvent{}
      |> OutboxEvent.changeset(%{
        aggregate_type: "future",
        aggregate_id: aggregate_id,
        topic: "future.unsupported",
        event_type: "future.event",
        idempotency_key: "future:#{aggregate_id}:unsupported",
        payload: %{}
      })
      |> Repo.insert!()

    assert {:noreply, _state} =
             OutboxDispatcher.handle_info(:poll, %{
               worker_id: "unknown-event-test",
               poll_interval_ms: 60_000
             })

    assert_receive :poll
    failed = Repo.get!(OutboxEvent, event.id)
    assert failed.status == :pending
    assert failed.last_error == "unsupported_outbox_event"
    assert failed.locked_by == nil
  end

  test "a poison aggregate is terminally failed without crashing the dispatcher" do
    missing_job_id = Ecto.UUID.generate()

    event =
      %OutboxEvent{}
      |> OutboxEvent.changeset(%{
        aggregate_type: "job",
        aggregate_id: missing_job_id,
        topic: "control_plane.jobs",
        event_type: "job.failed",
        idempotency_key: "job:#{missing_job_id}:poison",
        payload: %{},
        attempt_count: 9
      })
      |> Repo.insert!()

    assert {:noreply, _state} =
             OutboxDispatcher.handle_info(:poll, %{
               worker_id: "poison-event-test",
               poll_interval_ms: 60_000
             })

    assert_receive :poll
    failed = Repo.get!(OutboxEvent, event.id)
    assert failed.status == :failed
    assert failed.attempt_count == 10
    assert failed.last_error == "integration_dispatch_failed"
    assert failed.locked_by == nil
    assert {:error, :empty} = Outbox.claim("after-poison-event")
  end

  defp database_clock! do
    assert {:ok, %{rows: [[%DateTime{} = now]]}} =
             SQL.query(Repo, "SELECT clock_timestamp()", [])

    now
  end

  defp job_fixture do
    suffix = System.unique_integer([:positive])

    {:ok, project} =
      ControlPlane.create_project(%{
        name: "Outbox Reconciliation #{suffix}",
        slug: "outbox-reconciliation-#{suffix}"
      })

    {:ok, repository} =
      ControlPlane.create_repository(%{
        project_id: project.id,
        provider: :github,
        full_name: "owner/outbox-reconciliation-#{suffix}",
        github_repository_id: suffix,
        clone_url: "https://github.com/owner/outbox-reconciliation-#{suffix}.git"
      })

    {:ok, work_item} =
      ControlPlane.create_work_item(%{
        project_id: project.id,
        tracker_kind: :linear,
        external_id: "outbox-reconciliation-external-#{suffix}",
        identifier: "OUT-#{suffix}",
        title: "Reconcile expired job",
        state: "Todo"
      })

    {:ok, job} =
      ControlPlane.enqueue_job(%{
        work_item_id: work_item.id,
        repository_id: repository.id,
        kind: :agent,
        payload: %{
          "prompt" => "Reconcile the expired attempt",
          "workspaceKey" => "outbox-reconciliation-#{suffix}",
          "branch" => "codex/outbox-reconciliation-#{suffix}",
          "baseSha" => String.duplicate("a", 40)
        }
      })

    job
  end

  defp between?(value, lower, upper) do
    DateTime.compare(value, lower) in [:eq, :gt] and
      DateTime.compare(value, upper) in [:eq, :lt]
  end

  defp assert_eventually(fun, attempts \\ 100)

  defp assert_eventually(fun, attempts) when attempts > 0 do
    if fun.() do
      :ok
    else
      Process.sleep(20)
      assert_eventually(fun, attempts - 1)
    end
  end

  defp assert_eventually(_fun, 0), do: flunk("condition did not become true")

  defp wait_until(fun, attempts \\ 100)

  defp wait_until(fun, attempts) when attempts > 0 do
    if fun.() do
      :ok
    else
      Process.sleep(20)
      wait_until(fun, attempts - 1)
    end
  end

  defp wait_until(_fun, 0), do: flunk("timed out waiting for provider checkpoint")
end
