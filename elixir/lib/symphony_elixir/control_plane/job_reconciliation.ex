defmodule SymphonyElixir.ControlPlane.JobReconciliation do
  @moduledoc """
  Records an operator's terminal disposition of ambiguous automated work.

  Resolution never requeues the original job. Replacement work must have a
  separate identity so the original run, fencing token, and audit history stay
  intact.
  """

  import Ecto.Query

  alias SymphonyElixir.ControlPlane.AuditEvent
  alias SymphonyElixir.ControlPlane.Job
  alias SymphonyElixir.ControlPlane.OutboxEvent
  alias SymphonyElixir.ControlPlane.Provision
  alias SymphonyElixir.ControlPlane.SecretGuard
  alias SymphonyElixir.ControlPlane.SystemState
  alias SymphonyElixir.Repo

  @dispositions [:external_work_adopted, :replacement_created, :no_retry]
  @maximum_reference_bytes 500

  @type disposition :: :external_work_adopted | :replacement_created | :no_retry
  @type resolution :: %{job: Job.t(), disposition: disposition(), reference: String.t()}

  @spec dispositions() :: [disposition()]
  def dispositions, do: @dispositions

  @spec resolve(Ecto.UUID.t(), disposition(), String.t(), String.t(), keyword()) ::
          {:ok, resolution()} | {:error, Ecto.Changeset.t() | atom() | term()}
  def resolve(job_id, disposition, reference, actor, opts \\ []) when is_list(opts) do
    with {:ok, job_id} <- cast_uuid(job_id),
         true <- disposition in @dispositions,
         {:ok, reference} <- validate_reference(reference),
         {:ok, actor} <- Provision.operator_actor(actor),
         {:ok, test_now} <- test_now(opts) do
      Repo.transaction(fn ->
        resolve_in_transaction(job_id, disposition, reference, actor, test_now)
      end)
    else
      false -> {:error, :invalid_reconciliation_disposition}
      error -> error
    end
  end

  defp resolve_in_transaction(job_id, disposition, reference, actor, test_now) do
    job =
      Repo.one(from(job in Job, where: job.id == ^job_id, lock: "FOR UPDATE")) ||
        Repo.rollback(:job_not_found)

    unless job.status == :reconciliation_required,
      do: Repo.rollback(:job_reconciliation_not_required)

    now = SystemState.transaction_timestamp!(test_now)

    resolved_job =
      job
      |> Job.changeset(%{
        status: :canceled,
        completed_at: now,
        last_error: "reconciliation_resolved_#{disposition}"
      })
      |> update_or_rollback()

    %AuditEvent{}
    |> AuditEvent.changeset(%{
      actor: actor,
      action: "job.reconciliation_resolved",
      target_type: "job",
      target_id: job.id,
      occurred_at: now,
      metadata: %{
        "disposition" => Atom.to_string(disposition),
        "reference" => reference,
        "attempt_count" => job.attempt_count,
        "prior_error" => job.last_error
      }
    })
    |> insert_or_rollback()

    %OutboxEvent{}
    |> OutboxEvent.changeset(%{
      aggregate_type: "job",
      aggregate_id: job.id,
      topic: "control_plane.jobs",
      event_type: "job.canceled",
      idempotency_key: "job:#{job.id}:reconciliation-resolved",
      payload: %{"reason" => "operator_reconciliation", "disposition" => Atom.to_string(disposition)}
    })
    |> insert_or_rollback()

    %{job: resolved_job, disposition: disposition, reference: reference}
  end

  defp validate_reference(value) when is_binary(value) do
    reference = String.trim(value)

    if String.valid?(reference) and byte_size(reference) in 1..@maximum_reference_bytes and
         not String.contains?(reference, <<0>>) and
         not Regex.match?(~r/[\x00-\x1f\x7f]/u, reference) and
         is_nil(SecretGuard.secret_material_path(reference)) do
      {:ok, reference}
    else
      {:error, :invalid_reconciliation_reference}
    end
  end

  defp validate_reference(_value), do: {:error, :invalid_reconciliation_reference}

  defp cast_uuid(value) do
    case Ecto.UUID.cast(value) do
      {:ok, uuid} -> {:ok, uuid}
      :error -> {:error, :invalid_job_id}
    end
  end

  defp test_now(opts) do
    case Keyword.get(opts, :now) do
      nil -> {:ok, nil}
      %DateTime{} = now -> {:ok, now}
      _value -> {:error, :invalid_reconciliation_options}
    end
  end

  defp insert_or_rollback(changeset) do
    case Repo.insert(changeset) do
      {:ok, record} -> record
      {:error, invalid_changeset} -> Repo.rollback(invalid_changeset)
    end
  end

  defp update_or_rollback(changeset) do
    case Repo.update(changeset) do
      {:ok, record} -> record
      {:error, invalid_changeset} -> Repo.rollback(invalid_changeset)
    end
  end
end
