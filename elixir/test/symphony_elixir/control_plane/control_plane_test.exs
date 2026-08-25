defmodule SymphonyElixir.ControlPlaneTest do
  use SymphonyElixir.DataCase, async: true

  alias Ecto.Adapters.SQL
  alias Ecto.Adapters.SQL.Sandbox
  alias SymphonyElixir.ControlPlane
  alias SymphonyElixir.ControlPlane.ApprovalRequest
  alias SymphonyElixir.ControlPlane.AuditEvent
  alias SymphonyElixir.ControlPlane.Job
  alias SymphonyElixir.ControlPlane.Message
  alias SymphonyElixir.ControlPlane.Run
  alias SymphonyElixir.ControlPlane.RunEvent

  test "an approved protected job remains unexecutable and leaves its approval unconsumed" do
    %{repository: repository, work_item: work_item, worker: worker} = fixture_graph(["ios"])

    {:ok, job} =
      ControlPlane.enqueue_job(%{
        work_item_id: work_item.id,
        repository_id: repository.id,
        assigned_worker_id: worker.id,
        kind: :merge,
        required_capabilities: ["ios"],
        payload: %{"pull_request" => 42}
      })

    now = future_now()

    assert {:error, :no_job_available} =
             ControlPlane.claim_next_job(
               worker.id,
               worker.credential_generation,
               "macbook/session-1",
               now: now
             )

    {:ok, approval} =
      ControlPlane.request_approval(%{
        job_id: job.id,
        requested_by: "codex/macbook",
        reason: "Ready to merge"
      })

    assert approval.action == :merge
    assert approval.input_digest == job.approval_input_digest
    assert DateTime.diff(approval.expires_at, database_clock!(), :second) in 899..900
    {:ok, approved} = ControlPlane.decide_approval(approval.id, :approved, %{decided_by: "owner"})
    assert approved.status == :approved

    {:ok, unassigned_worker} =
      ControlPlane.register_worker(%{
        name: "unassigned-protected-worker-#{System.unique_integer([:positive])}",
        host: "unassigned-protected-worker.test",
        platform: "macos",
        status: :online,
        draining: false,
        registered_credential_generation: 1,
        capabilities: ["ios"],
        credential: "unassigned-protected-worker-#{String.duplicate("u", 48)}"
      })

    assert {:error, :no_job_available} =
             ControlPlane.claim_next_job(
               unassigned_worker.id,
               unassigned_worker.credential_generation,
               "unassigned/session",
               now: now
             )

    assert {:error, :no_job_available} =
             ControlPlane.claim_next_job(
               worker.id,
               worker.credential_generation,
               "macbook/session-1",
               now: now
             )

    assert %Job{status: :queued, attempt_count: 0} = Repo.get!(Job, job.id)
    assert Repo.get!(ApprovalRequest, approval.id).status == :approved
    assert Repo.aggregate(from(run in Run, where: run.job_id == ^job.id), :count) == 0
  end

  test "approval becomes stale when protected job input changes" do
    %{repository: repository, work_item: work_item, worker: worker} = fixture_graph([])

    {:ok, job} =
      ControlPlane.enqueue_job(%{
        work_item_id: work_item.id,
        repository_id: repository.id,
        assigned_worker_id: worker.id,
        kind: :deploy,
        payload: %{"artifact" => "sha-a"}
      })

    {:ok, approval} = ControlPlane.request_approval(%{job_id: job.id, requested_by: "codex"})

    {:ok, _approved} =
      ControlPlane.decide_approval(approval.id, :approved, %{decided_by: "owner"})

    changed_job = job |> Job.changeset(%{payload: %{"artifact" => "sha-b"}}) |> Repo.update!()
    refute changed_job.approval_input_digest == approval.input_digest

    assert {:error, :no_job_available} =
             ControlPlane.claim_next_job(
               worker.id,
               worker.credential_generation,
               "worker/session",
               now: future_now()
             )
  end

  test "approval actors and reasons reject secret or unsafe text without partial persistence" do
    %{repository: repository, work_item: work_item, worker: worker} = fixture_graph([])

    {:ok, job} =
      ControlPlane.enqueue_job(%{
        work_item_id: work_item.id,
        repository_id: repository.id,
        assigned_worker_id: worker.id,
        kind: :merge,
        payload: %{"pull_request" => 42}
      })

    secret = "ghp_#{String.duplicate("s", 30)}"

    invalid_requests = [
      %{job_id: job.id, requested_by: secret},
      %{job_id: job.id, requested_by: "owner", reason: secret},
      %{job_id: job.id, requested_by: "owner\nspoofed"},
      %{job_id: job.id, requested_by: "owner", reason: String.duplicate("r", 2_001)}
    ]

    for attrs <- invalid_requests do
      assert {:error, %Ecto.Changeset{valid?: false}} = ControlPlane.request_approval(attrs)
    end

    assert Repo.aggregate(ApprovalRequest, :count) == 0

    assert Repo.aggregate(
             from(event in AuditEvent, where: event.action == "approval.requested"),
             :count
           ) == 0

    assert {:ok, approval} =
             ControlPlane.request_approval(%{
               job_id: job.id,
               requested_by: "owner@example.test",
               reason: "Reviewed exact merge target"
             })

    invalid_decisions = [
      %{decided_by: secret},
      %{decided_by: "owner@example.test", reason: secret},
      %{decided_by: "owner\tspoofed"},
      %{decided_by: "owner@example.test", reason: String.duplicate("r", 2_001)}
    ]

    for attrs <- invalid_decisions do
      assert {:error, %Ecto.Changeset{valid?: false}} =
               ControlPlane.decide_approval(approval.id, :approved, attrs)
    end

    assert Repo.get!(ApprovalRequest, approval.id).status == :pending

    assert Repo.aggregate(
             from(event in AuditEvent, where: event.action == "approval.approved"),
             :count
           ) == 0
  end

  test "approval expiry and decisions use an authoritative PostgreSQL timestamp" do
    %{repository: repository, work_item: work_item, worker: worker} = fixture_graph([])

    {:ok, job} =
      ControlPlane.enqueue_job(%{
        work_item_id: work_item.id,
        repository_id: repository.id,
        assigned_worker_id: worker.id,
        kind: :deploy,
        payload: %{"artifact" => "database-clock"}
      })

    before_request = database_clock!()
    assert {:ok, approval} = ControlPlane.request_approval(%{job_id: job.id, requested_by: "codex"})
    after_request = database_clock!()

    request_time = DateTime.add(approval.expires_at, -900, :second)
    assert between?(request_time, before_request, after_request)

    authoritative_time = DateTime.add(after_request, 37, :second)

    projected =
      approval
      |> ApprovalRequest.decision_changeset(
        :approved,
        %{decided_by: "owner"},
        authoritative_time
      )
      |> Ecto.Changeset.apply_changes()

    assert projected.decided_at == authoritative_time

    before_decision = database_clock!()

    assert {:ok, decided} =
             ControlPlane.decide_approval(approval.id, :approved, %{decided_by: "owner"})

    after_decision = database_clock!()
    assert between?(decided.decided_at, before_decision, after_decision)
  end

  test "approval expiration and its decided timestamp use the PostgreSQL clock" do
    %{repository: repository, work_item: work_item, worker: worker} = fixture_graph([])

    {:ok, job} =
      ControlPlane.enqueue_job(%{
        work_item_id: work_item.id,
        repository_id: repository.id,
        assigned_worker_id: worker.id,
        kind: :merge
      })

    assert {:ok, approval} =
             ControlPlane.request_approval(%{job_id: job.id, requested_by: "codex"})

    expired_at = DateTime.add(database_clock!(), -1, :second)

    ApprovalRequest
    |> where([approval_request], approval_request.id == ^approval.id)
    |> Repo.update_all(set: [expires_at: expired_at])

    before_decision = database_clock!()

    assert {:error, :approval_expired} =
             ControlPlane.decide_approval(approval.id, :approved, %{decided_by: "owner"})

    after_decision = database_clock!()
    expired = Repo.get!(ApprovalRequest, approval.id)
    assert expired.status == :expired
    assert between?(expired.decided_at, before_decision, after_decision)
  end

  test "enqueue default availability uses PostgreSQL time and preserves an explicit value" do
    %{repository: repository, work_item: work_item} = fixture_graph([])

    before_enqueue = database_clock!()

    assert {:ok, defaulted} =
             ControlPlane.enqueue_job(%{
               work_item_id: work_item.id,
               repository_id: repository.id,
               kind: :agent
             })

    after_enqueue = database_clock!()
    assert between?(defaulted.available_at, before_enqueue, after_enqueue)

    explicit_available_at = DateTime.add(after_enqueue, 1_800, :second)

    assert {:ok, explicit} =
             ControlPlane.enqueue_job(%{
               work_item_id: work_item.id,
               repository_id: repository.id,
               kind: :agent,
               available_at: explicit_available_at
             })

    assert explicit.available_at == explicit_available_at
  end

  test "dependencies and worker capability lists constrain claim order" do
    %{repository: repository, work_item: work_item, worker: worker} =
      fixture_graph(["ios", "xcode"])

    {:ok, prerequisite} =
      ControlPlane.enqueue_job(%{
        work_item_id: work_item.id,
        repository_id: repository.id,
        kind: :agent,
        priority: 1,
        required_capabilities: ["ios"]
      })

    {:ok, dependent} =
      ControlPlane.enqueue_job(%{
        work_item_id: work_item.id,
        repository_id: repository.id,
        kind: :agent,
        priority: 100,
        required_capabilities: ["ios", "xcode"]
      })

    {:ok, _dependency} =
      ControlPlane.add_dependency(%{job_id: dependent.id, depends_on_job_id: prerequisite.id})

    now = future_now()

    {:ok, first_claim} =
      ControlPlane.claim_next_job(
        worker.id,
        worker.credential_generation,
        "worker/session",
        now: now
      )

    assert first_claim.job.id == prerequisite.id

    {:ok, %{job: completed}} =
      ControlPlane.finish_job(
        prerequisite.id,
        worker.id,
        worker.credential_generation,
        first_claim.lease_token,
        first_claim.fencing_token,
        :succeeded,
        %{input_tokens: 10, output_tokens: 20}
      )

    assert completed.status == :succeeded

    {:ok, second_claim} =
      ControlPlane.claim_next_job(
        worker.id,
        worker.credential_generation,
        "worker/session",
        now: DateTime.add(now, 1, :second)
      )

    assert second_claim.job.id == dependent.id
  end

  test "dependency insertion rejects cycles while allowing cross-project edges" do
    first = fixture_graph([])
    second = fixture_graph([])

    {:ok, service_job} =
      ControlPlane.enqueue_job(%{
        work_item_id: first.work_item.id,
        repository_id: first.repository.id,
        kind: :agent
      })

    {:ok, ios_job} =
      ControlPlane.enqueue_job(%{
        work_item_id: second.work_item.id,
        repository_id: second.repository.id,
        kind: :agent
      })

    assert first.project.id != second.project.id

    assert {:ok, dependency} =
             ControlPlane.add_dependency(%{
               job_id: ios_job.id,
               depends_on_job_id: service_job.id
             })

    assert dependency.job_id == ios_job.id
    assert dependency.depends_on_job_id == service_job.id

    assert {:error, :job_dependency_cycle} =
             ControlPlane.add_dependency(%{
               job_id: service_job.id,
               depends_on_job_id: ios_job.id
             })
  end

  test "competing workers claim a queued job at most once" do
    %{repository: repository, work_item: work_item, worker: first_worker} = fixture_graph([])
    suffix = System.unique_integer([:positive])

    {:ok, second_worker} =
      ControlPlane.register_worker(%{
        name: "competing-worker-#{suffix}",
        host: "competing-host-#{suffix}",
        platform: "windows",
        status: :online,
        draining: false,
        registered_credential_generation: 1,
        capabilities: [],
        repository_ids: [repository.id],
        credential: "#{String.duplicate("c", 48)}-#{suffix}"
      })

    {:ok, job} =
      ControlPlane.enqueue_job(%{
        work_item_id: work_item.id,
        repository_id: repository.id,
        kind: :agent
      })

    now = future_now()

    tasks =
      [first_worker, second_worker]
      |> Enum.map(fn worker ->
        Task.async(fn ->
          receive do
            :claim ->
              ControlPlane.claim_next_job(
                worker.id,
                worker.credential_generation,
                "#{worker.name}/session",
                now: now
              )
          end
        end)
      end)

    Enum.each(tasks, fn task ->
      Sandbox.allow(Repo, self(), task.pid)
      send(task.pid, :claim)
    end)

    results = Enum.map(tasks, &Task.await(&1, 5_000))
    job_id = job.id

    assert Enum.count(results, &match?({:ok, %{job: %Job{id: ^job_id}}}, &1)) == 1
    assert Enum.count(results, &match?({:error, :no_job_available}, &1)) == 1
    assert Repo.aggregate(from(run in Run, where: run.job_id == ^job.id), :count) == 1
  end

  test "expired unprotected leases stop for reconciliation without a retry run" do
    %{repository: repository, work_item: work_item, worker: worker} = fixture_graph([])

    {:ok, job} =
      ControlPlane.enqueue_job(%{
        work_item_id: work_item.id,
        repository_id: repository.id,
        kind: :agent
      })

    now = future_now()

    {:ok, first_claim} =
      ControlPlane.claim_next_job(
        worker.id,
        worker.credential_generation,
        "worker/session-a",
        lease_seconds: 10,
        now: now
      )

    assert {:error, :no_job_available} =
             ControlPlane.claim_next_job(worker.id, worker.credential_generation, "worker/session-b",
               lease_seconds: 10,
               now: DateTime.add(now, 11, :second)
             )

    reconciled_job = Repo.get!(Job, job.id)
    assert reconciled_job.status == :reconciliation_required
    assert reconciled_job.attempt_count == 1
    assert reconciled_job.lease_fencing_token == first_claim.fencing_token
    assert is_nil(reconciled_job.lease_token_digest)

    runs = Repo.all(from(run in Run, where: run.job_id == ^job.id, order_by: run.attempt_number))
    assert Enum.map(runs, & &1.status) == [:timed_out]
  end

  test "protected approvals never enter the worker lease lifecycle" do
    %{repository: repository, work_item: work_item, worker: worker} = fixture_graph([])

    {:ok, job} =
      ControlPlane.enqueue_job(%{
        work_item_id: work_item.id,
        repository_id: repository.id,
        assigned_worker_id: worker.id,
        kind: :destructive,
        payload: %{"operation" => "drop-preview-environment"}
      })

    {:ok, approval} = ControlPlane.request_approval(%{job_id: job.id, requested_by: "codex"})

    {:ok, _approved} =
      ControlPlane.decide_approval(approval.id, :approved, %{decided_by: "owner"})

    now = future_now()

    assert {:error, :no_job_available} =
             ControlPlane.claim_next_job(
               worker.id,
               worker.credential_generation,
               "worker/session",
               lease_seconds: 10,
               now: now
             )

    assert {:error, :no_job_available} =
             ControlPlane.claim_next_job(
               worker.id,
               worker.credential_generation,
               "worker/retry",
               now: DateTime.add(now, 11, :second)
             )

    assert %Job{status: :queued, attempt_count: 0} = Repo.get!(Job, job.id)
    assert Repo.get!(ApprovalRequest, approval.id).status == :approved
    assert Repo.aggregate(from(run in Run, where: run.job_id == ^job.id), :count) == 0
  end

  test "lease token and fencing protect renew, run events, and completion" do
    %{repository: repository, work_item: work_item, worker: worker} = fixture_graph([])

    {:ok, job} =
      ControlPlane.enqueue_job(%{
        work_item_id: work_item.id,
        repository_id: repository.id,
        kind: :agent
      })

    now = future_now()

    {:ok, claim} =
      ControlPlane.claim_next_job(
        worker.id,
        worker.credential_generation,
        "worker/session",
        now: now
      )

    assert {:error, :lease_lost} =
             ControlPlane.renew_job_lease(
               job.id,
               worker.id,
               worker.credential_generation,
               "incorrect-token",
               claim.fencing_token,
               now: now
             )

    assert {:error, :lease_lost} =
             ControlPlane.append_run_event(
               claim.run.id,
               worker.credential_generation,
               claim.lease_token,
               claim.fencing_token + 1,
               %{
                 kind: "codex.turn.completed",
                 source_sequence: 1,
                 payload: %{}
               }
             )

    event_attrs = %{kind: "codex.turn.completed", source_sequence: 1, payload: %{"turn" => 1}}

    {:ok, event} =
      ControlPlane.append_run_event(
        claim.run.id,
        worker.credential_generation,
        claim.lease_token,
        claim.fencing_token,
        event_attrs
      )

    {:ok, replayed_event} =
      ControlPlane.append_run_event(
        claim.run.id,
        worker.credential_generation,
        claim.lease_token,
        claim.fencing_token,
        event_attrs
      )

    assert event.sequence == 2
    assert replayed_event.id == event.id
    assert replayed_event.source_sequence == 1

    assert {:error, :event_idempotency_conflict} =
             ControlPlane.append_run_event(
               claim.run.id,
               worker.credential_generation,
               claim.lease_token,
               claim.fencing_token,
               %{
                 kind: "codex.turn.completed",
                 source_sequence: 1,
                 payload: %{"turn" => 2}
               }
             )

    {:ok, renewed} =
      ControlPlane.renew_job_lease(
        job.id,
        worker.id,
        worker.credential_generation,
        claim.lease_token,
        claim.fencing_token,
        now: now
      )

    assert DateTime.compare(renewed.lease_expires_at, claim.job.lease_expires_at) in [:eq, :gt]

    {:ok, %{job: completed_job, run: completed_run}} =
      ControlPlane.finish_job(
        job.id,
        worker.id,
        worker.credential_generation,
        claim.lease_token,
        claim.fencing_token,
        :succeeded,
        %{
          input_tokens: 100,
          output_tokens: 50,
          metadata: %{
            "final_response" => "Implemented the shared route contract and verified the API suite.",
            "head_sha" => String.duplicate("d", 40)
          },
          event_payload: %{"result" => "ok"}
        }
      )

    assert completed_job.status == :succeeded
    assert completed_job.lease_token_digest == nil
    assert completed_run.status == :succeeded
    assert completed_run.input_tokens == 100
    assert completed_run.output_tokens == 50

    assert %Message{
             recipient: "next-agent",
             kind: :status,
             body: "Automated Codex handoff:\n" <> _,
             payload: %{
               "source_run_id" => source_run_id,
               "head_sha" => head_sha
             }
           } = Repo.get_by!(Message, run_id: completed_run.id)

    assert source_run_id == completed_run.id
    assert head_sha == String.duplicate("d", 40)

    assert Repo.aggregate(
             from(stored_event in RunEvent, where: stored_event.run_id == ^claim.run.id),
             :count
           ) == 4
  end

  defp fixture_graph(capabilities) do
    suffix = System.unique_integer([:positive])

    {:ok, project} =
      ControlPlane.create_project(%{
        name: "Route Planner #{suffix}",
        slug: "route-planner-#{suffix}"
      })

    {:ok, repository} =
      ControlPlane.create_repository(%{
        project_id: project.id,
        provider: :github,
        full_name: "owner/route-planner-#{suffix}",
        github_repository_id: suffix,
        clone_url: "https://github.com/owner/route-planner-#{suffix}.git"
      })

    {:ok, work_item} =
      ControlPlane.create_work_item(%{
        project_id: project.id,
        tracker_kind: :linear,
        external_id: "external-#{suffix}",
        identifier: "RP-#{suffix}",
        title: "Pilot task",
        state: "Todo"
      })

    {:ok, worker} =
      ControlPlane.register_worker(%{
        name: "worker-#{suffix}",
        host: "worker-host-#{suffix}",
        platform: "macos",
        status: :online,
        draining: false,
        registered_credential_generation: 1,
        capabilities: capabilities,
        repository_ids: [repository.id],
        credential: "#{String.duplicate("w", 48)}-#{suffix}"
      })

    %{project: project, repository: repository, work_item: work_item, worker: worker}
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

  defp future_now, do: DateTime.add(DateTime.utc_now(), 1, :second)
end
