defmodule SymphonyElixir.ControlPlane.Snapshot do
  @moduledoc """
  Read-only, bounded dashboard projection over PostgreSQL control-plane state.
  """

  import Ecto.Query

  alias SymphonyElixir.ControlPlane.ApprovalRequest
  alias SymphonyElixir.ControlPlane.CoordinationContext
  alias SymphonyElixir.ControlPlane.Job
  alias SymphonyElixir.ControlPlane.ManualHandoffPackage
  alias SymphonyElixir.ControlPlane.ManualReservation
  alias SymphonyElixir.ControlPlane.Message
  alias SymphonyElixir.ControlPlane.OutboxEvent
  alias SymphonyElixir.ControlPlane.Project
  alias SymphonyElixir.ControlPlane.PullRequestProjection
  alias SymphonyElixir.ControlPlane.Run
  alias SymphonyElixir.ControlPlane.Worker
  alias SymphonyElixir.Repo

  @job_limit 100
  @reconciliation_job_limit 100
  @approval_limit 100
  @worker_limit 100
  @pull_request_limit 100
  @manual_reservation_limit 100
  @operator_message_limit 50

  @open_manual_statuses [
    :active,
    :reconciling,
    :reconciliation_required,
    :release_verifying,
    :expired
  ]

  @closed_manual_statuses [:completed, :released, :canceled]

  @type snapshot :: %{
          counts: map(),
          jobs: [Job.t()],
          reconciliation_jobs: [Job.t()],
          coordination_context_overflows: %{optional(Ecto.UUID.t()) => map()},
          reservable_jobs: [Job.t()],
          active_reservations: [ManualReservation.t()],
          reservation_history: [ManualReservation.t()],
          handoff_packages: %{
            optional(Ecto.UUID.t()) => {:ok, ManualHandoffPackage.package_result()} | {:error, atom()}
          },
          approvals: [ApprovalRequest.t()],
          workers: [Worker.t()],
          operator_messages: [Message.t()],
          pull_requests: [PullRequestProjection.t()],
          generated_at: DateTime.t()
        }

  @spec load() :: {:ok, snapshot()} | {:error, :database_unavailable}
  def load, do: load_snapshot(nil)

  @spec load(String.t()) :: {:ok, snapshot()} | {:error, :database_unavailable | :operator_required}
  def load(operator) when is_binary(operator) and byte_size(operator) > 0, do: load_snapshot(operator)
  def load(_operator), do: {:error, :operator_required}

  defp load_snapshot(operator) do
    active_reservations = manual_reservations(@open_manual_statuses, operator)
    jobs = jobs()

    {:ok,
     %{
       counts: counts(),
       jobs: jobs,
       reconciliation_jobs: reconciliation_jobs(),
       coordination_context_overflows: coordination_context_overflows(jobs),
       reservable_jobs: reservable_jobs(),
       active_reservations: active_reservations,
       reservation_history: manual_reservations(@closed_manual_statuses, operator),
       handoff_packages: handoff_packages(active_reservations, operator),
       approvals: approvals(),
       workers: workers(),
       operator_messages: operator_messages(operator),
       pull_requests: pull_requests(),
       generated_at: DateTime.utc_now()
     }}
  rescue
    _error in [DBConnection.ConnectionError, Postgrex.Error] -> {:error, :database_unavailable}
  end

  defp counts do
    job_counts =
      Job
      |> group_by([job], job.status)
      |> select([job], {job.status, count(job.id)})
      |> Repo.all()
      |> Map.new()

    %{
      queued: Map.get(job_counts, :queued, 0),
      reserved: Map.get(job_counts, :reserved, 0),
      running: Map.get(job_counts, :running, 0),
      reconciliation_required: Map.get(job_counts, :reconciliation_required, 0),
      succeeded: Map.get(job_counts, :succeeded, 0),
      failed: Map.get(job_counts, :failed, 0),
      canceled: Map.get(job_counts, :canceled, 0),
      pending_approvals: Repo.aggregate(from(approval in ApprovalRequest, where: approval.status == :pending), :count),
      online_workers: Repo.aggregate(from(worker in Worker, where: worker.status == :online), :count),
      unread_messages:
        Repo.aggregate(
          from(message in Message,
            where: message.recipient == "operator" and is_nil(message.read_at)
          ),
          :count
        ),
      failed_outbox: Repo.aggregate(from(event in OutboxEvent, where: event.status == :failed), :count),
      failing_pull_requests:
        Repo.aggregate(
          from(projection in PullRequestProjection, where: projection.check_state == :failure),
          :count
        ),
      projects: Repo.aggregate(Project, :count)
    }
  end

  defp jobs do
    Job
    |> order_by([job], desc: job.inserted_at)
    |> limit(@job_limit)
    |> preload([:work_item, :repository, :assigned_worker])
    |> Repo.all()
  end

  defp reconciliation_jobs do
    Job
    |> where([job], job.status == :reconciliation_required)
    |> order_by([job], desc: job.updated_at, desc: job.id)
    |> limit(@reconciliation_job_limit)
    |> preload([:work_item, :repository, :assigned_worker])
    |> Repo.all()
  end

  defp reservable_jobs do
    now = DateTime.utc_now()

    Job
    |> where(
      [job],
      job.kind == :agent and job.status == :queued and is_nil(job.approval_action) and
        is_nil(job.assigned_worker_id) and is_nil(job.lease_owner) and job.available_at <= ^now and
        job.attempt_count < job.max_attempts
    )
    |> order_by([job], desc: job.priority, asc: job.inserted_at)
    |> limit(@job_limit)
    |> preload([:work_item, :repository])
    |> Repo.all()
  end

  defp coordination_context_overflows([]), do: %{}

  defp coordination_context_overflows(jobs) do
    job_ids = Enum.map(jobs, & &1.id)

    Run
    |> where([run], run.job_id in ^job_ids)
    |> distinct([run], run.job_id)
    |> order_by([run], asc: run.job_id, desc: run.inserted_at, desc: run.id)
    |> Repo.all()
    |> Enum.reduce(%{}, fn run, overflows ->
      summary = CoordinationContext.summary(run.coordination_context_manifest)

      if summary.truncated,
        do: Map.put(overflows, run.job_id, summary),
        else: overflows
    end)
  end

  defp manual_reservations(_statuses, nil), do: []

  defp manual_reservations(statuses, operator) do
    ManualReservation
    |> where([reservation], reservation.status in ^statuses and reservation.operator == ^operator)
    |> order_by([reservation], desc: reservation.inserted_at)
    |> limit(@manual_reservation_limit)
    |> preload([:message, job: [:work_item, :repository]])
    |> Repo.all()
  end

  defp handoff_packages(_reservations, nil), do: %{}

  defp handoff_packages(reservations, operator) do
    Map.new(reservations, fn reservation ->
      {reservation.id, ManualHandoffPackage.build(reservation.id, operator)}
    end)
  end

  defp approvals do
    ApprovalRequest
    |> where([approval], approval.status == :pending)
    |> order_by([approval], asc: approval.inserted_at)
    |> limit(@approval_limit)
    |> preload(job: [:work_item, :repository])
    |> Repo.all()
  end

  defp workers do
    Worker
    |> order_by([worker], asc: worker.name)
    |> limit(@worker_limit)
    |> preload(repository_scopes: :repository)
    |> Repo.all()
  end

  defp operator_messages(nil), do: []

  defp operator_messages(_operator) do
    Message
    |> where([message], message.recipient == "operator")
    |> order_by([message], desc: message.inserted_at, desc: message.id)
    |> limit(@operator_message_limit)
    |> preload(job: [:work_item, :repository])
    |> Repo.all()
  end

  defp pull_requests do
    PullRequestProjection
    |> order_by([projection], desc: projection.updated_at)
    |> limit(@pull_request_limit)
    |> preload([:repository, job: :work_item])
    |> Repo.all()
  end
end
