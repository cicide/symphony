defmodule Mix.Tasks.Symphony.Job.Reconciliation.Resolve do
  @moduledoc """
  Records the terminal disposition of a reconciliation job.

      mix symphony.job.reconciliation.resolve \
        --job-id 00000000-0000-0000-0000-000000000000 \
        --disposition replacement_created \
        --reference RP-123 \
        --actor owner@example.test \
        --confirm-reconciliation-disposition

  The task never requeues the original job or calls an external provider.
  """

  use Mix.Task

  alias SymphonyElixir.ControlPlane.JobReconciliation
  alias SymphonyElixir.ControlPlane.TaskRuntime

  @shortdoc "Resolve an operator-reviewed reconciliation job"
  @switches [
    job_id: :string,
    disposition: :string,
    reference: :string,
    actor: :string,
    confirm_reconciliation_disposition: :boolean
  ]

  @impl Mix.Task
  @spec run([String.t()]) :: :ok
  def run(args) do
    {opts, positional} = OptionParser.parse!(args, strict: @switches)

    if positional != [], do: Mix.raise("unexpected positional arguments")

    unless Keyword.get(opts, :confirm_reconciliation_disposition, false),
      do: Mix.raise("--confirm-reconciliation-disposition is required")

    job_id = required!(opts, :job_id)
    disposition = disposition!(opts)
    reference = required!(opts, :reference)
    actor = required!(opts, :actor)

    TaskRuntime.start_repo!()

    case JobReconciliation.resolve(job_id, disposition, reference, actor) do
      {:ok, resolution} ->
        Jason.encode!(%{
          jobId: resolution.job.id,
          status: resolution.job.status,
          disposition: resolution.disposition,
          reference: resolution.reference,
          originalJobRequeued: false
        })
        |> Mix.shell().info()

        :ok

      {:error, reason} ->
        Mix.raise("job reconciliation failed: #{safe_reason(reason)}")
    end
  end

  defp disposition!(opts) do
    case required!(opts, :disposition) do
      "external_work_adopted" -> :external_work_adopted
      "replacement_created" -> :replacement_created
      "no_retry" -> :no_retry
      _value -> Mix.raise("--disposition must be external_work_adopted, replacement_created, or no_retry")
    end
  end

  defp required!(opts, key) do
    case Keyword.get(opts, key) do
      value when is_binary(value) ->
        case String.trim(value) do
          "" -> Mix.raise("--#{option_name(key)} is required")
          normalized -> normalized
        end

      _value ->
        Mix.raise("--#{option_name(key)} is required")
    end
  end

  defp option_name(key), do: key |> Atom.to_string() |> String.replace("_", "-")

  defp safe_reason(:invalid_actor), do: "invalid_actor"
  defp safe_reason(:invalid_job_id), do: "invalid_job_id"
  defp safe_reason(:invalid_reconciliation_reference), do: "invalid_reconciliation_reference"
  defp safe_reason(:job_not_found), do: "job_not_found"
  defp safe_reason(:job_reconciliation_not_required), do: "job_reconciliation_not_required"
  defp safe_reason(%Ecto.Changeset{}), do: "constraint_violation"
  defp safe_reason(_reason), do: "control_plane_error"
end
