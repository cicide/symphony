defmodule Mix.Tasks.Symphony.Job.AddDependency do
  @moduledoc """
  Adds an explicit prerequisite edge between two existing jobs.

      mix symphony.job.add_dependency --job-id UUID \
        --depends-on-job-id PREREQUISITE_UUID --actor owner \
        --confirm-dependency

  The task accepts cross-project and cross-repository edges. The control plane
  serializes the endpoint jobs, rejects cycles, and appends audit evidence in
  the same transaction.
  """

  use Mix.Task

  alias SymphonyElixir.ControlPlane
  alias SymphonyElixir.ControlPlane.TaskRuntime

  @shortdoc "Add an explicit, cycle-safe job prerequisite"
  @switches [
    job_id: :string,
    depends_on_job_id: :string,
    actor: :string,
    confirm_dependency: :boolean
  ]

  @impl Mix.Task
  @spec run([String.t()]) :: :ok
  def run(args) do
    {opts, positional} = OptionParser.parse!(args, strict: @switches)

    if positional != [], do: Mix.raise("unexpected positional arguments")
    unless Keyword.get(opts, :confirm_dependency, false), do: Mix.raise("--confirm-dependency is required")

    job_id = uuid_required!(opts, :job_id)
    depends_on_job_id = uuid_required!(opts, :depends_on_job_id)
    actor = required!(opts, :actor)

    if job_id == depends_on_job_id,
      do: Mix.raise("--depends-on-job-id must identify a different job")

    TaskRuntime.start_repo!()

    case ControlPlane.add_dependency(
           %{job_id: job_id, depends_on_job_id: depends_on_job_id},
           actor
         ) do
      {:ok, dependency} ->
        Mix.shell().info(
          Jason.encode!(%{
            dependencyId: dependency.id,
            jobId: dependency.job_id,
            dependsOnJobId: dependency.depends_on_job_id
          })
        )

        :ok

      {:error, reason} ->
        Mix.raise("job dependency addition failed: #{safe_reason(reason)}")
    end
  end

  defp uuid_required!(opts, key) do
    value = required!(opts, key)

    case Ecto.UUID.cast(value) do
      {:ok, uuid} -> uuid
      :error -> Mix.raise("--#{String.replace(Atom.to_string(key), "_", "-")} must be a UUID")
    end
  end

  defp required!(opts, key) do
    case opts |> Keyword.get(key) |> normalize() do
      nil -> Mix.raise("--#{String.replace(Atom.to_string(key), "_", "-")} is required")
      value -> value
    end
  end

  defp normalize(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      value -> value
    end
  end

  defp normalize(_value), do: nil

  defp safe_reason(:invalid_actor), do: "invalid_actor"
  defp safe_reason(:job_dependency_cycle), do: "job_dependency_cycle"
  defp safe_reason(%Ecto.Changeset{}), do: "constraint_violation"
  defp safe_reason(_reason), do: "control_plane_error"
end
