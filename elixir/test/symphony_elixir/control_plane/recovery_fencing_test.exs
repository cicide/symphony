defmodule SymphonyElixir.ControlPlane.RecoveryFencingTest do
  use SymphonyElixir.DataCase, async: false

  alias Ecto.Adapters.SQL
  alias SymphonyElixir.ControlPlane
  alias SymphonyElixir.ControlPlane.Job
  alias SymphonyElixir.ControlPlane.OutboxEvent
  alias SymphonyElixir.ControlPlane.Recovery
  alias SymphonyElixir.ControlPlane.SystemState
  alias SymphonyElixir.GitHubApp.PullRequestPoller
  alias SymphonyElixir.Integrations.OutboxDispatcher
  alias SymphonyElixir.Linear.InboundPoller

  test "fresh migration requires and permits exactly one explicit first activation" do
    now = DateTime.utc_now()

    SystemState
    |> Repo.update_all(
      set: [
        maintenance_mode: true,
        provider_writes_disabled: true,
        recovery_required: true,
        fencing_epoch: 1,
        recovery_started_epoch: 0,
        recovery_started_at: now,
        fencing_epoch_bumped_at: now,
        fencing_epoch_bumped_by: "system:migration",
        resumed_at: nil,
        resumed_by: nil,
        updated_at: now
      ]
    )

    assert {:error, :system_recovery_required} = SystemState.startup_status(1)
    assert {:ok, activated} = Recovery.resume(1, "owner:initial-activation-test")
    refute activated.maintenance_mode
    refute activated.provider_writes_disabled
    refute activated.recovery_required
    assert {:ok, _state} = SystemState.startup_status(1)

    assert {:error, :recovery_not_required} =
             Recovery.resume(1, "owner:initial-activation-test")
  end

  test "a populated pre-fencing migration must bump epoch before first activation" do
    graph = fixture_graph()
    now = DateTime.utc_now()

    SystemState
    |> Repo.update_all(
      set: [
        maintenance_mode: true,
        provider_writes_disabled: true,
        recovery_required: true,
        fencing_epoch: 1,
        recovery_started_epoch: 0,
        recovery_started_at: now,
        fencing_epoch_bumped_at: now,
        fencing_epoch_bumped_by: "system:migration",
        resumed_at: nil,
        resumed_by: nil,
        updated_at: now
      ]
    )

    assert Repo.get!(Job, graph.job.id)

    assert {:error, :initial_activation_fencing_epoch_bump_required} =
             Recovery.resume(1, "owner:populated-initial-activation-test")

    assert {:ok, bumped} =
             Recovery.bump_epoch(1, "owner:populated-initial-activation-test")

    assert bumped.fencing_epoch == 2

    assert {:ok, resumed} =
             Recovery.resume(2, "owner:populated-initial-activation-test")

    refute resumed.recovery_required
  end

  test "offline epoch bump rejects the old bearer and its active lease" do
    graph = fixture_graph()

    {:ok, claim} =
      ControlPlane.claim_next_job(
        graph.worker.id,
        graph.worker.credential_generation,
        "worker/recovery-test"
      )

    assert claim.job.lease_system_fencing_epoch == 1
    assert {:ok, _worker} = ControlPlane.authenticate_worker(graph.credential)
    assert {:ok, _state} = SystemState.startup_status(1)

    assert {:ok, entered} = Recovery.enter(1, "owner:recovery-test")
    assert entered.maintenance_mode
    assert entered.provider_writes_disabled
    assert entered.recovery_required
    assert {:error, :system_recovery_required} = SystemState.startup_status(1)

    assert {:error, :offline_fencing_epoch_bump_required} =
             Recovery.resume(1, "owner:recovery-test")

    assert {:ok, bumped} = Recovery.bump_epoch(1, "owner:recovery-test")
    assert bumped.fencing_epoch == 2
    assert bumped.stale_worker_credentials == 1
    assert bumped.stale_running_job_leases == 1

    assert {:error, :unavailable} = ControlPlane.authenticate_worker(graph.credential)

    assert {:error, :system_recovery_required} =
             ControlPlane.renew_job_lease(
               graph.job.id,
               graph.worker.id,
               graph.worker.credential_generation,
               claim.lease_token,
               claim.fencing_token
             )

    assert {:ok, resumed} = Recovery.resume(2, "owner:recovery-test")
    refute resumed.maintenance_mode
    refute resumed.provider_writes_disabled
    refute resumed.recovery_required
    assert {:ok, _state} = SystemState.startup_status(2)

    assert {:error, :invalid_credential} = ControlPlane.authenticate_worker(graph.credential)

    assert {:error, :worker_credential_stale} =
             ControlPlane.renew_job_lease(
               graph.job.id,
               graph.worker.id,
               graph.worker.credential_generation,
               claim.lease_token,
               claim.fencing_token
             )

    assert {:ok, rotated} =
             ControlPlane.rotate_worker_credential(graph.worker.id, "owner:recovery-test")

    assert rotated.worker.system_fencing_epoch == 2
    assert {:ok, authenticated} = ControlPlane.authenticate_worker(rotated.credential)
    assert authenticated.id == graph.worker.id
    assert {:error, :invalid_credential} = ControlPlane.authenticate_worker(graph.credential)
  end

  test "job claim and renewal timestamps come from PostgreSQL" do
    graph = fixture_graph()
    before_claim = database_clock!()

    assert {:ok, claim} =
             ControlPlane.claim_next_job(
               graph.worker.id,
               graph.worker.credential_generation,
               "worker/database-clock",
               lease_seconds: 17
             )

    after_claim = database_clock!()
    assert between?(claim.job.claimed_at, before_claim, after_claim)
    assert claim.run.started_at == claim.job.claimed_at
    assert claim.run.heartbeat_at == claim.job.claimed_at
    assert claim.job.lease_expires_at == DateTime.add(claim.job.claimed_at, 17, :second)

    before_renewal = database_clock!()

    assert {:ok, renewed} =
             ControlPlane.renew_job_lease(
               graph.job.id,
               graph.worker.id,
               graph.worker.credential_generation,
               claim.lease_token,
               claim.fencing_token,
               lease_seconds: 19
             )

    renewal_time = DateTime.add(renewed.lease_expires_at, -19, :second)
    after_renewal = database_clock!()
    assert between?(renewal_time, before_renewal, after_renewal)
  end

  test "Linear, GitHub polling, and outbox provider dispatch stay at zero until resume" do
    parent = self()
    aggregate_id = Ecto.UUID.generate()

    event =
      %OutboxEvent{}
      |> OutboxEvent.changeset(%{
        aggregate_type: "job",
        aggregate_id: aggregate_id,
        topic: "integration.slack",
        event_type: "slack.recovery_probe",
        idempotency_key: "recovery-probe:#{aggregate_id}",
        payload: %{}
      })
      |> Repo.insert!()

    assert {:ok, _entered} = Recovery.enter(1, "owner:provider-gate-test")
    assert {:ok, bumped} = Recovery.bump_epoch(1, "owner:provider-gate-test")
    assert bumped.fencing_epoch == 2

    assert {:error, :system_recovery_required} =
             InboundPoller.run_once(
               projects_fun: fn ->
                 send(parent, :linear_projects_called)
                 []
               end,
               linear_client_fun: fn ->
                 send(parent, :linear_client_called)
                 {:ok, :client}
               end
             )

    assert {:error, :system_recovery_required} =
             PullRequestPoller.reconcile_once(
               client_fun: fn ->
                 send(parent, :github_client_called)
                 {:ok, :client}
               end,
               token_fun: fn _, _, _ ->
                 send(parent, :github_token_called)
                 {:ok, :token}
               end,
               status_fun: fn _, _, _, _, _, _, _ ->
                 send(parent, :github_status_called)
                 {:error, :unexpected}
               end
             )

    assert {:ok, dispatcher_state} =
             OutboxDispatcher.init(
               name: nil,
               worker_id: "recovery-gate-test",
               poll_interval_ms: 1_000,
               lease_ms: 100,
               lease_renew_interval_ms: 50,
               dispatch_timeout_ms: 1_000,
               dispatch_fun: fn claimed_event ->
                 send(parent, {:provider_dispatch_called, claimed_event.id})
                 {:ok, []}
               end
             )

    assert {:noreply, ^dispatcher_state} =
             OutboxDispatcher.handle_info(:poll, dispatcher_state)

    refute_received :linear_projects_called
    refute_received :linear_client_called
    refute_received :github_client_called
    refute_received :github_token_called
    refute_received :github_status_called
    refute_received {:provider_dispatch_called, _event_id}
    assert Repo.get!(OutboxEvent, event.id).status == :pending

    assert {:ok, _resumed} = Recovery.resume(2, "owner:provider-gate-test")

    assert {:noreply, ^dispatcher_state} =
             OutboxDispatcher.handle_info(:poll, dispatcher_state)

    assert_receive {:provider_dispatch_called, event_id}
    assert event_id == event.id
    assert Repo.get!(OutboxEvent, event.id).status == :delivered
  end

  defp fixture_graph do
    suffix = System.unique_integer([:positive])
    credential = "symw_v1_#{String.duplicate("r", 48)}#{suffix}"

    {:ok, project} =
      ControlPlane.create_project(%{
        name: "Recovery #{suffix}",
        slug: "recovery-#{suffix}"
      })

    {:ok, repository} =
      ControlPlane.create_repository(%{
        project_id: project.id,
        provider: :github,
        full_name: "owner/recovery-#{suffix}",
        github_repository_id: suffix,
        clone_url: "https://github.com/owner/recovery-#{suffix}.git"
      })

    {:ok, work_item} =
      ControlPlane.create_work_item(%{
        project_id: project.id,
        tracker_kind: :linear,
        external_id: "recovery-external-#{suffix}",
        identifier: "REC-#{suffix}",
        title: "Recovery fence",
        state: "Todo"
      })

    {:ok, worker} =
      ControlPlane.register_worker(%{
        name: "recovery-worker-#{suffix}",
        host: "recovery-worker-#{suffix}.test",
        platform: "windows",
        status: :online,
        draining: false,
        registered_credential_generation: 1,
        capabilities: [],
        repository_ids: [repository.id],
        credential: credential
      })

    {:ok, job} =
      ControlPlane.enqueue_job(%{
        work_item_id: work_item.id,
        repository_id: repository.id,
        kind: :agent
      })

    %{worker: worker, credential: credential, job: job}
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
