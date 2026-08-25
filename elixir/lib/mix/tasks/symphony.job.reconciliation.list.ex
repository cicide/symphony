defmodule Mix.Tasks.Symphony.Job.Reconciliation.List do
  @moduledoc """
  Lists the first bounded batch of jobs that require operator reconciliation.

      mix symphony.job.reconciliation.list --limit 100

  This task is read-only. It never retries, cancels, or otherwise mutates a job.
  After terminally resolving reviewed rows, run the same command again with
  offset zero. Never advance an offset while the active set is changing; repeat
  from the beginning until `jobs` is empty.
  """

  use Mix.Task

  import Ecto.Query

  alias SymphonyElixir.ControlPlane.Job
  alias SymphonyElixir.ControlPlane.TaskRuntime
  alias SymphonyElixir.Repo

  @default_limit 100
  @maximum_limit 500
  @shortdoc "List jobs requiring reconciliation"
  @switches [limit: :integer, offset: :integer]

  @impl Mix.Task
  @spec run([String.t()]) :: :ok
  def run(args) do
    {opts, positional} = OptionParser.parse!(args, strict: @switches)

    if positional != [], do: Mix.raise("unexpected positional arguments")

    limit = bounded_integer!(opts, :limit, @default_limit, 1, @maximum_limit)
    require_zero_offset!(opts)

    TaskRuntime.start_repo!()

    jobs =
      Job
      |> where([job], job.status == :reconciliation_required)
      |> order_by([job], desc: job.updated_at, desc: job.id)
      |> limit(^limit)
      |> preload([:work_item, :repository])
      |> Repo.all()

    total =
      Repo.aggregate(
        from(job in Job, where: job.status == :reconciliation_required),
        :count
      )

    Jason.encode!(%{
      total: total,
      limit: limit,
      offset: 0,
      listedCount: length(jobs),
      drainMode: "repeat_offset_zero",
      operatorInstruction:
        "Review and terminally resolve only listed job IDs, then rerun this command with offset 0. " <>
          "Never increment offset; stop only when a fresh result has an empty jobs array.",
      jobs: Enum.map(jobs, &serialize_job/1)
    })
    |> Mix.shell().info()

    :ok
  end

  defp bounded_integer!(opts, key, default, minimum, maximum) do
    case Keyword.get(opts, key, default) do
      value when is_integer(value) and value >= minimum and value <= maximum -> value
      _value -> Mix.raise("--#{key} must be between #{minimum} and #{maximum}")
    end
  end

  defp require_zero_offset!(opts) do
    offsets = Keyword.get_values(opts, :offset)

    if Enum.all?(offsets, &(&1 == 0)) do
      :ok
    else
      Mix.raise(
        "--offset must be 0; reconciliation rows leave the active set as they are resolved, " <>
          "so rerun the same offset-zero listing until jobs is empty"
      )
    end
  end

  defp serialize_job(job) do
    %{
      id: job.id,
      workItem: job.work_item.identifier,
      repository: job.repository.full_name,
      branch: Map.get(job.payload || %{}, "branch"),
      reason: job.last_error,
      attemptCount: job.attempt_count,
      detectedAt: DateTime.to_iso8601(job.updated_at)
    }
  end
end
