defmodule SymphonyElixir.ControlPlane.JobReconciliationTest do
  use SymphonyElixir.DataCase, async: true

  import Ecto.Query

  alias SymphonyElixir.ControlPlane
  alias SymphonyElixir.ControlPlane.AuditEvent
  alias SymphonyElixir.ControlPlane.Job
  alias SymphonyElixir.ControlPlane.JobReconciliation
  alias SymphonyElixir.ControlPlane.OutboxEvent

  test "terminally resolves reviewed ambiguity without requeuing the original" do
    graph = fixture_graph()
    now = ~U[2026-08-25 12:34:56Z]

    graph.job
    |> Job.changeset(%{
      status: :reconciliation_required,
      attempt_count: 1,
      last_error: "lease_expired_reconciliation_required"
    })
    |> Repo.update!()

    assert {:ok, resolution} =
             JobReconciliation.resolve(
               graph.job.id,
               :replacement_created,
               "RP-REPLACEMENT-42",
               "owner@example.test",
               now: now
             )

    assert resolution.job.status == :canceled
    assert resolution.job.completed_at
    assert resolution.job.last_error == "reconciliation_resolved_replacement_created"
    assert Repo.aggregate(Job, :count) == 1

    audit =
      Repo.get_by!(AuditEvent,
        target_id: graph.job.id,
        action: "job.reconciliation_resolved"
      )

    assert audit.actor == "owner@example.test"
    assert audit.metadata["disposition"] == "replacement_created"
    assert audit.metadata["reference"] == "RP-REPLACEMENT-42"
    assert audit.metadata["prior_error"] == "lease_expired_reconciliation_required"
    assert audit.occurred_at == resolution.job.completed_at

    assert Repo.get_by!(OutboxEvent,
             aggregate_id: graph.job.id,
             event_type: "job.canceled"
           )

    assert {:error, :job_reconciliation_not_required} =
             JobReconciliation.resolve(
               graph.job.id,
               :no_retry,
               "second-resolution-must-not-duplicate-evidence",
               "owner@example.test"
             )

    assert Repo.aggregate(
             from(event in AuditEvent,
               where:
                 event.target_id == ^graph.job.id and
                   event.action == "job.reconciliation_resolved"
             ),
             :count
           ) == 1

    assert Repo.aggregate(
             from(event in OutboxEvent,
               where: event.aggregate_id == ^graph.job.id and event.event_type == "job.canceled"
             ),
             :count
           ) == 1
  end

  test "rejects queued jobs and secret-bearing references without mutation" do
    graph = fixture_graph()

    assert {:error, :job_reconciliation_not_required} =
             JobReconciliation.resolve(
               graph.job.id,
               :no_retry,
               "owner-reviewed-no-retry",
               "owner@example.test"
             )

    secret_reference = "ghp_#{String.duplicate("s", 30)}"

    assert {:error, :invalid_reconciliation_reference} =
             JobReconciliation.resolve(
               graph.job.id,
               :replacement_created,
               secret_reference,
               "owner@example.test"
             )

    assert Repo.get!(Job, graph.job.id).status == :queued
    refute inspect(Repo.all(AuditEvent)) =~ secret_reference
  end

  defp fixture_graph do
    suffix = System.unique_integer([:positive])

    {:ok, project} =
      ControlPlane.create_project(%{
        name: "Job reconciliation #{suffix}",
        slug: "job-reconciliation-#{suffix}"
      })

    {:ok, repository} =
      ControlPlane.create_repository(%{
        project_id: project.id,
        provider: :github,
        full_name: "owner/job-reconciliation-#{suffix}",
        github_repository_id: suffix,
        clone_url: "https://github.com/owner/job-reconciliation-#{suffix}.git"
      })

    {:ok, work_item} =
      ControlPlane.create_work_item(%{
        project_id: project.id,
        tracker_kind: :linear,
        external_id: "job-reconciliation-#{suffix}",
        identifier: "RECON-#{suffix}",
        title: "Reconcile ambiguous automated work",
        state: "Todo"
      })

    {:ok, job} =
      ControlPlane.enqueue_job(%{
        work_item_id: work_item.id,
        repository_id: repository.id,
        kind: :agent,
        payload: %{"branch" => "codex/reconciliation-#{suffix}"}
      })

    %{job: job}
  end
end
