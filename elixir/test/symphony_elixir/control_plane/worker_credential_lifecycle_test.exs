defmodule SymphonyElixir.ControlPlane.WorkerCredentialLifecycleTest do
  use SymphonyElixir.DataCase, async: false

  import Ecto.Query

  alias SymphonyElixir.ControlPlane
  alias SymphonyElixir.ControlPlane.AuditEvent
  alias SymphonyElixir.ControlPlane.Job
  alias SymphonyElixir.ControlPlane.Message
  alias SymphonyElixir.ControlPlane.OutboxEvent
  alias SymphonyElixir.ControlPlane.Provision
  alias SymphonyElixir.ControlPlane.RepositoryCredentialRateLimit
  alias SymphonyElixir.ControlPlane.Run
  alias SymphonyElixir.ControlPlane.RunEvent
  alias SymphonyElixir.ControlPlane.Worker
  alias SymphonyElixir.ControlPlane.WorkerRepositoryScope

  test "revocation rejects the old bearer, fences active work, and rotation remains drained" do
    graph = fixture_graph()
    now = DateTime.utc_now()

    assert {:ok, claim} =
             ControlPlane.claim_next_job(
               graph.worker.id,
               graph.worker.credential_generation,
               "worker:#{graph.worker.id}",
               now: now
             )

    assert {:ok, %{worker: revoked, fenced_jobs: 1}} =
             ControlPlane.revoke_worker_credential(graph.worker.id, "owner@example.test")

    assert revoked.revoked_at
    assert revoked.draining
    assert revoked.status == :unhealthy
    assert revoked.credential_generation == 2
    assert {:error, :invalid_credential} = ControlPlane.authenticate_worker(graph.credential)

    assert %Run{status: :canceled, error: "worker credential revoked or rotated"} =
             Repo.get!(Run, claim.run.id)

    assert %Job{
             status: :reconciliation_required,
             assigned_worker_id: nil,
             lease_token_digest: nil,
             last_error: "worker_credential_fenced_reconciliation_required"
           } = Repo.get!(Job, graph.job.id)

    assert {:error, :worker_credential_stale} =
             ControlPlane.renew_job_lease(
               graph.job.id,
               graph.worker.id,
               graph.worker.credential_generation,
               claim.lease_token,
               claim.fencing_token,
               now: now
             )

    assert {:error, :worker_credential_revoked} =
             ControlPlane.set_worker_draining(
               graph.worker.id,
               false,
               "owner@example.test"
             )

    assert {:ok, %{worker: rotated, credential: replacement, fenced_jobs: 0}} =
             ControlPlane.rotate_worker_credential(graph.worker.id, "owner@example.test")

    assert replacement =~ ~r/\Asymw_v1_[A-Za-z0-9_-]{64}\z/
    assert rotated.credential_generation == 3
    assert rotated.registered_credential_generation == 1
    assert rotated.revoked_at == nil
    assert rotated.status == :offline
    assert rotated.draining
    assert {:error, :invalid_credential} = ControlPlane.authenticate_worker(graph.credential)
    assert {:ok, %Worker{id: worker_id}} = ControlPlane.authenticate_worker(replacement)
    assert worker_id == graph.worker.id

    assert {:error, :worker_registration_required} =
             ControlPlane.heartbeat_worker(
               graph.worker.id,
               rotated.credential_generation
             )

    assert {:error, :worker_registration_required} =
             ControlPlane.set_worker_draining(
               graph.worker.id,
               false,
               "owner@example.test"
             )

    assert {:ok, registered} =
             ControlPlane.update_worker_registration(graph.worker.id, rotated.credential_generation, %{
               name: graph.worker.name,
               platform: graph.worker.platform,
               capabilities: graph.worker.capabilities,
               max_concurrency: graph.worker.max_concurrency,
               architecture: "x64",
               protocol_version: 1,
               version: "test"
             })

    assert registered.status == :online
    assert registered.draining
    assert registered.registered_credential_generation == registered.credential_generation

    assert {:ok, resumed} =
             ControlPlane.set_worker_draining(
               graph.worker.id,
               false,
               "owner@example.test"
             )

    refute resumed.draining

    assert {:error, :no_job_available} =
             ControlPlane.claim_next_job(
               graph.worker.id,
               registered.credential_generation,
               "worker:#{graph.worker.id}"
             )

    audit_wire =
      AuditEvent
      |> where([event], event.target_id == ^graph.worker.id)
      |> Repo.all()
      |> Enum.map(& &1.metadata)
      |> Jason.encode!()

    refute audit_wire =~ graph.credential
    refute audit_wire =~ replacement
    assert Repo.get_by!(AuditEvent, action: "worker.credential_revoked").metadata["fenced_jobs"] == 1
    assert Repo.get_by!(AuditEvent, action: "worker.credential_rotated").metadata["fenced_jobs"] == 0
  end

  test "a reconciled cross-worker retry always advances the job fencing token" do
    graph = fixture_graph()

    high_generation_worker =
      graph.worker
      |> Worker.changeset(%{fencing_generation: 50})
      |> Repo.update!()

    assert {:ok, first_claim} =
             ControlPlane.claim_next_job(
               high_generation_worker.id,
               high_generation_worker.credential_generation,
               "worker:#{high_generation_worker.id}"
             )

    assert first_claim.fencing_token == 51

    assert {:ok, %{fenced_jobs: 1}} =
             ControlPlane.revoke_worker_credential(
               high_generation_worker.id,
               "owner@example.test"
             )

    fenced_job = Repo.get!(Job, graph.job.id)
    assert fenced_job.status == :reconciliation_required

    fenced_job
    |> Job.changeset(%{
      status: :queued,
      assigned_worker_id: nil,
      available_at: DateTime.utc_now(),
      last_error: nil
    })
    |> Repo.update!()

    suffix = System.unique_integer([:positive])
    replacement_credential = "cross-worker-#{suffix}-#{String.duplicate("c", 48)}"

    assert {:ok, replacement_worker} =
             ControlPlane.register_worker(%{
               name: "cross-worker-retry-#{suffix}",
               host: "cross-worker-retry.test",
               platform: "linux",
               status: :online,
               draining: false,
               registered_credential_generation: 1,
               capabilities: [],
               repository_ids: [graph.repository.id],
               max_concurrency: 1,
               credential: replacement_credential
             })

    assert replacement_worker.fencing_generation == 0

    assert {:ok, retry_claim} =
             ControlPlane.claim_next_job(
               replacement_worker.id,
               replacement_worker.credential_generation,
               "worker:#{replacement_worker.id}"
             )

    assert retry_claim.job.id == graph.job.id
    assert retry_claim.fencing_token == first_claim.fencing_token + 1
    assert Repo.get!(Worker, replacement_worker.id).fencing_generation == retry_claim.fencing_token
  end

  test "an expired running job is fenced for reconciliation instead of reassigned" do
    graph = fixture_graph()
    claim_time = DateTime.utc_now()

    assert {:ok, first_claim} =
             ControlPlane.claim_next_job(
               graph.worker.id,
               graph.worker.credential_generation,
               "worker:#{graph.worker.id}",
               now: claim_time
             )

    first_claim.job
    |> Job.changeset(%{lease_expires_at: DateTime.add(claim_time, -1, :second)})
    |> Repo.update!()

    suffix = System.unique_integer([:positive])

    assert {:ok, replacement_worker} =
             ControlPlane.register_worker(%{
               name: "expired-lease-reconciler-#{suffix}",
               host: "expired-lease-reconciler.test",
               platform: "linux",
               status: :online,
               draining: false,
               registered_credential_generation: 1,
               capabilities: [],
               repository_ids: [graph.repository.id],
               max_concurrency: 1,
               credential: "expired-lease-#{suffix}-#{String.duplicate("e", 48)}"
             })

    assert {:error, :no_job_available} =
             ControlPlane.claim_next_job(
               replacement_worker.id,
               replacement_worker.credential_generation,
               "worker:#{replacement_worker.id}",
               now: DateTime.add(claim_time, 1, :second)
             )

    assert %Job{
             status: :reconciliation_required,
             assigned_worker_id: nil,
             lease_owner: nil,
             lease_expires_at: nil,
             lease_token_digest: nil,
             lease_fencing_token: first_fencing_token,
             last_error: "lease_expired_reconciliation_required"
           } = Repo.get!(Job, graph.job.id)

    assert first_fencing_token == first_claim.fencing_token
    assert %Run{status: :timed_out} = Repo.get!(Run, first_claim.run.id)
    assert Repo.aggregate(from(run in Run, where: run.job_id == ^graph.job.id), :count) == 1

    assert Repo.get_by!(OutboxEvent,
             aggregate_id: graph.job.id,
             event_type: "job.reconciliation_required"
           )
  end

  test "the independent sweep fences an expired lease while every worker is drained" do
    graph = fixture_graph()
    claim_time = DateTime.utc_now()

    assert {:ok, claim} =
             ControlPlane.claim_next_job(
               graph.worker.id,
               graph.worker.credential_generation,
               "worker:#{graph.worker.id}",
               now: claim_time
             )

    claim.job
    |> Job.changeset(%{lease_expires_at: DateTime.add(claim_time, -1, :second)})
    |> Repo.update!()

    graph.worker
    |> Worker.changeset(%{draining: true, status: :offline})
    |> Repo.update!()

    assert {:ok, 1} =
             ControlPlane.reconcile_expired_job_leases(now: DateTime.add(claim_time, 1, :second))

    assert %Job{status: :reconciliation_required} = Repo.get!(Job, graph.job.id)
    assert %Run{status: :timed_out} = Repo.get!(Run, claim.run.id)

    assert Repo.get_by!(OutboxEvent,
             aggregate_id: graph.job.id,
             event_type: "job.reconciliation_required"
           )
  end

  test "repository scope constrains both job claim and later credential authorization" do
    graph = fixture_graph()
    suffix = System.unique_integer([:positive])

    {:ok, unscoped_repository} =
      ControlPlane.create_repository(%{
        project_id: graph.project.id,
        provider: :github,
        full_name: "owner/unscoped-credential-#{suffix}",
        github_repository_id: 1_000_000_000 + suffix,
        clone_url: "https://github.com/owner/unscoped-credential-#{suffix}.git"
      })

    {:ok, unscoped_job} =
      ControlPlane.enqueue_job(%{
        work_item_id: graph.work_item.id,
        repository_id: unscoped_repository.id,
        kind: :agent,
        priority: 100
      })

    assert {:ok, claim} =
             ControlPlane.claim_next_job(
               graph.worker.id,
               graph.worker.credential_generation,
               "worker:#{graph.worker.id}"
             )

    assert claim.job.id == graph.job.id
    assert Repo.get!(Job, unscoped_job.id).status == :queued

    {1, nil} =
      Repo.delete_all(
        from(scope in WorkerRepositoryScope,
          where:
            scope.worker_id == ^graph.worker.id and
              scope.repository_id == ^graph.repository.id
        )
      )

    assert {:error, :repository_credentials_not_allowed} =
             ControlPlane.authorize_repository_credentials(
               claim.run.id,
               graph.worker.id,
               graph.worker.credential_generation,
               claim.lease_token,
               claim.fencing_token,
               :fetch
             )
  end

  test "an authenticated request is fenced by its observed credential generation" do
    graph = fixture_graph()
    now = DateTime.utc_now()

    assert {:ok, authenticated} = ControlPlane.authenticate_worker(graph.credential)
    stale_generation = authenticated.credential_generation

    assert {:ok, claim} =
             ControlPlane.claim_next_job(
               authenticated.id,
               stale_generation,
               "worker:#{authenticated.id}",
               now: now
             )

    assert {:ok, operator_message} =
             ControlPlane.create_message(%{
               job_id: graph.job.id,
               sender: "operator",
               recipient: "worker",
               kind: :coordination,
               body: "Generation fencing test",
               payload: %{}
             })

    assert {:ok, %{worker: rotated}} =
             ControlPlane.rotate_worker_credential(graph.worker.id, "owner@example.test")

    registration = %{
      name: graph.worker.name,
      platform: graph.worker.platform,
      capabilities: graph.worker.capabilities,
      max_concurrency: graph.worker.max_concurrency,
      architecture: "x64",
      protocol_version: 1,
      version: "stale-test"
    }

    event = %{
      source_sequence: 1,
      kind: "turn_completed",
      occurred_at: now,
      payload: %{"turn" => 1}
    }

    message = %{
      client_message_id: Ecto.UUID.generate(),
      kind: "status",
      recipient: "operator",
      body: "This stale message must not persist"
    }

    stale_results = [
      ControlPlane.update_worker_registration(graph.worker.id, stale_generation, registration),
      ControlPlane.heartbeat_worker(graph.worker.id, stale_generation),
      ControlPlane.claim_next_job(
        graph.worker.id,
        stale_generation,
        "worker:#{graph.worker.id}",
        now: now
      ),
      ControlPlane.renew_run_lease(
        claim.run.id,
        graph.worker.id,
        stale_generation,
        claim.lease_token,
        claim.fencing_token,
        now: now
      ),
      ControlPlane.renew_job_lease(
        graph.job.id,
        graph.worker.id,
        stale_generation,
        claim.lease_token,
        claim.fencing_token,
        now: now
      ),
      ControlPlane.append_worker_run_event(
        claim.run.id,
        graph.worker.id,
        stale_generation,
        claim.lease_token,
        claim.fencing_token,
        event
      ),
      ControlPlane.append_run_event(
        claim.run.id,
        stale_generation,
        claim.lease_token,
        claim.fencing_token,
        event
      ),
      ControlPlane.list_coordination_messages(
        claim.run.id,
        graph.worker.id,
        stale_generation,
        claim.lease_token,
        claim.fencing_token,
        now: now
      ),
      ControlPlane.append_worker_coordination_message(
        claim.run.id,
        graph.worker.id,
        stale_generation,
        claim.lease_token,
        claim.fencing_token,
        message
      ),
      ControlPlane.acknowledge_coordination_messages(
        claim.run.id,
        graph.worker.id,
        stale_generation,
        claim.lease_token,
        claim.fencing_token,
        [operator_message.id]
      ),
      ControlPlane.authorize_repository_credentials(
        claim.run.id,
        graph.worker.id,
        stale_generation,
        claim.lease_token,
        claim.fencing_token,
        :fetch,
        now: now
      ),
      ControlPlane.record_repository_credential_configuration_error(
        claim.run.id,
        graph.worker.id,
        stale_generation,
        claim.lease_token,
        claim.fencing_token,
        :missing_github_app_id
      ),
      ControlPlane.finish_run(
        claim.run.id,
        graph.worker.id,
        stale_generation,
        claim.lease_token,
        claim.fencing_token,
        :succeeded
      ),
      ControlPlane.finish_job(
        graph.job.id,
        graph.worker.id,
        stale_generation,
        claim.lease_token,
        claim.fencing_token,
        :succeeded
      )
    ]

    assert Enum.all?(stale_results, &(&1 == {:error, :worker_credential_stale}))

    persisted_worker = Repo.get!(Worker, graph.worker.id)
    assert persisted_worker.credential_generation == rotated.credential_generation
    assert persisted_worker.registered_credential_generation == stale_generation
    assert persisted_worker.status == :offline
    assert persisted_worker.draining

    assert {:error, :worker_registration_required} =
             ControlPlane.set_worker_draining(
               graph.worker.id,
               false,
               "owner@example.test"
             )

    assert Repo.get!(Message, operator_message.id).delivered_at == nil
    assert Repo.get!(Message, operator_message.id).read_at == nil
    assert Repo.get_by(Message, client_message_id: message.client_message_id) == nil

    worker_source = "worker:#{graph.worker.id}"

    assert Repo.aggregate(
             from(event in RunEvent,
               where: event.run_id == ^claim.run.id and event.source == ^worker_source
             ),
             :count
           ) == 0

    assert Repo.aggregate(RepositoryCredentialRateLimit, :count) == 0
    assert Repo.get!(Job, graph.job.id).attempt_count == 1
  end

  test "fresh provisioning stays drained and unregistered through heartbeat until owner resume" do
    graph = fixture_graph()
    suffix = System.unique_integer([:positive])

    assert {:ok, %{worker: pending, credential: credential}} =
             Provision.create_worker(
               %{
                 name: "pending-worker-#{suffix}",
                 host: "pending-worker-#{suffix}.test",
                 platform: "linux",
                 capabilities: [],
                 repository_ids: [graph.repository.id],
                 max_concurrency: 1,
                 metadata: %{}
               },
               "owner@example.test"
             )

    assert pending.status == :offline
    assert pending.draining
    assert pending.registered_credential_generation == nil
    assert credential =~ ~r/\Asymw_v1_[A-Za-z0-9_-]{64}\z/
    assert {:ok, authenticated} = ControlPlane.authenticate_worker(credential)

    assert {:error, :worker_registration_required} =
             ControlPlane.heartbeat_worker(pending.id, authenticated.credential_generation)

    assert {:error, :worker_registration_required} =
             ControlPlane.claim_next_job(
               pending.id,
               authenticated.credential_generation,
               "worker:#{pending.id}"
             )

    assert Repo.get!(Job, graph.job.id).attempt_count == 0

    assert {:ok, registered} =
             ControlPlane.update_worker_registration(
               pending.id,
               authenticated.credential_generation,
               %{
                 name: pending.name,
                 platform: pending.platform,
                 capabilities: pending.capabilities,
                 max_concurrency: pending.max_concurrency,
                 architecture: "x86_64",
                 protocol_version: 1,
                 version: "test"
               }
             )

    assert registered.status == :online
    assert registered.draining
    assert registered.registered_credential_generation == registered.credential_generation

    assert {:error, :worker_draining} =
             ControlPlane.claim_next_job(
               registered.id,
               registered.credential_generation,
               "worker:#{registered.id}"
             )

    assert {:ok, resumed} =
             ControlPlane.set_worker_draining(
               registered.id,
               false,
               "owner@example.test"
             )

    assert {:ok, claim} =
             ControlPlane.claim_next_job(
               resumed.id,
               resumed.credential_generation,
               "worker:#{resumed.id}"
             )

    assert claim.job.id == graph.job.id
  end

  test "revoking a worker cannot cause an approved protected job to execute" do
    graph = fixture_graph()

    {:ok, protected_job} =
      ControlPlane.enqueue_job(%{
        work_item_id: graph.work_item.id,
        repository_id: graph.repository.id,
        assigned_worker_id: graph.worker.id,
        kind: :merge,
        payload: %{"pull_request" => 42}
      })

    {:ok, approval} =
      ControlPlane.request_approval(%{
        job_id: protected_job.id,
        requested_by: "coordinator"
      })

    {:ok, _approval} =
      ControlPlane.decide_approval(approval.id, :approved, %{decided_by: "owner@example.test"})

    assert {:ok, %{fenced_jobs: 0}} =
             ControlPlane.revoke_worker_credential(graph.worker.id, "owner@example.test")

    assert %Job{status: :queued, attempt_count: 0, assigned_worker_id: worker_id} =
             Repo.get!(Job, protected_job.id)

    assert worker_id == graph.worker.id
    assert Repo.get!(SymphonyElixir.ControlPlane.ApprovalRequest, approval.id).status == :approved
    assert Repo.aggregate(from(run in Run, where: run.job_id == ^protected_job.id), :count) == 0
  end

  defp fixture_graph do
    suffix = System.unique_integer([:positive])
    credential = "credential-lifecycle-#{suffix}-#{String.duplicate("c", 48)}"

    {:ok, project} =
      ControlPlane.create_project(%{
        name: "Credential lifecycle #{suffix}",
        slug: "credential-lifecycle-#{suffix}"
      })

    {:ok, repository} =
      ControlPlane.create_repository(%{
        project_id: project.id,
        provider: :github,
        full_name: "owner/credential-lifecycle-#{suffix}",
        github_repository_id: suffix,
        clone_url: "https://github.com/owner/credential-lifecycle-#{suffix}.git"
      })

    {:ok, work_item} =
      ControlPlane.create_work_item(%{
        project_id: project.id,
        tracker_kind: :linear,
        external_id: "credential-lifecycle-#{suffix}",
        identifier: "CRED-#{suffix}",
        title: "Credential lifecycle",
        state: "Todo"
      })

    {:ok, worker} =
      ControlPlane.register_worker(%{
        name: "credential-lifecycle-worker-#{suffix}",
        host: "credential-lifecycle-worker.test",
        platform: "linux",
        status: :online,
        draining: false,
        registered_credential_generation: 1,
        capabilities: [],
        repository_ids: [repository.id],
        max_concurrency: 1,
        credential: credential
      })

    {:ok, job} =
      ControlPlane.enqueue_job(%{
        work_item_id: work_item.id,
        repository_id: repository.id,
        kind: :agent,
        payload: %{}
      })

    %{
      project: project,
      repository: repository,
      work_item: work_item,
      worker: worker,
      job: job,
      credential: credential
    }
  end
end
