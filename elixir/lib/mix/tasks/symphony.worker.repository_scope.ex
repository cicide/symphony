defmodule :"Elixir.Mix.Tasks.Symphony.Worker.Repository-scope" do
  @moduledoc """
  Adds or removes one repository scope for an existing, drained worker.

      mix symphony.worker.repository-scope --add --worker-id WORKER_UUID \
        --repository-id REPOSITORY_UUID --actor owner \
        --confirm-worker-scope-change

      mix symphony.worker.repository-scope --remove --worker-id WORKER_UUID \
        --repository-id REPOSITORY_UUID --actor owner \
        --confirm-worker-scope-change

  The task changes only local PostgreSQL configuration. It refuses a worker
  that is not draining or still has a running job and writes audit evidence in
  the same transaction as the scope mutation.
  """

  use Mix.Task

  alias SymphonyElixir.ControlPlane.Provision
  alias SymphonyElixir.ControlPlane.TaskRuntime

  @shortdoc "Add or remove an existing worker's repository scope"
  @switches [
    add: :boolean,
    remove: :boolean,
    worker_id: :string,
    repository_id: :string,
    actor: :string,
    confirm_worker_scope_change: :boolean
  ]

  @impl Mix.Task
  @spec run([String.t()]) :: :ok
  def run(args) do
    {opts, positional} = OptionParser.parse!(args, strict: @switches)

    if positional != [], do: Mix.raise("unexpected positional arguments")

    unless Keyword.get(opts, :confirm_worker_scope_change, false),
      do: Mix.raise("--confirm-worker-scope-change is required")

    operation = operation!(opts)
    worker_id = uuid_required!(opts, :worker_id)
    repository_id = uuid_required!(opts, :repository_id)
    actor = trusted_actor!(opts)

    TaskRuntime.start_repo!()

    case Provision.change_worker_repository_scope(
           worker_id,
           repository_id,
           operation,
           actor
         ) do
      {:ok, result} ->
        Mix.shell().info(
          Jason.encode!(%{
            workerId: result.worker.id,
            repositoryId: result.repository.id,
            operation: Atom.to_string(result.operation)
          })
        )

        :ok

      {:error, reason} ->
        Mix.raise("worker repository scope change failed: #{safe_reason(reason)}")
    end
  end

  defp operation!(opts) do
    case {Keyword.get(opts, :add, false), Keyword.get(opts, :remove, false)} do
      {true, false} -> :add
      {false, true} -> :remove
      _invalid -> Mix.raise("exactly one of --add or --remove is required")
    end
  end

  defp uuid_required!(opts, key) do
    value = required!(opts, key)

    case Ecto.UUID.cast(value) do
      {:ok, uuid} -> uuid
      :error -> Mix.raise("--#{option_name(key)} must be a UUID")
    end
  end

  defp trusted_actor!(opts) do
    actor = required!(opts, :actor)

    case Provision.operator_actor(actor) do
      {:ok, trusted_actor} -> trusted_actor
      {:error, :invalid_actor} -> Mix.raise("--actor must be a bounded trusted operator identifier")
    end
  end

  defp required!(opts, key) do
    case opts |> Keyword.get(key) |> normalize() do
      nil -> Mix.raise("--#{option_name(key)} is required")
      value -> value
    end
  end

  defp normalize(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      normalized -> normalized
    end
  end

  defp normalize(_value), do: nil

  defp option_name(key), do: String.replace(Atom.to_string(key), "_", "-")

  defp safe_reason(:invalid_actor), do: "invalid_actor"

  defp safe_reason(:invalid_worker_repository_scope_change),
    do: "invalid_worker_repository_scope_change"

  defp safe_reason(:repository_not_found), do: "repository_not_found"
  defp safe_reason(:worker_not_draining), do: "worker_not_draining"
  defp safe_reason(:worker_not_found), do: "worker_not_found"

  defp safe_reason(:worker_repository_scope_active_jobs),
    do: "worker_repository_scope_active_jobs"

  defp safe_reason(:worker_repository_scope_already_exists),
    do: "worker_repository_scope_already_exists"

  defp safe_reason(:worker_repository_scope_limit_reached),
    do: "worker_repository_scope_limit_reached"

  defp safe_reason(:worker_repository_scope_not_found),
    do: "worker_repository_scope_not_found"

  defp safe_reason(%Ecto.Changeset{}), do: "constraint_violation"
  defp safe_reason(_reason), do: "control_plane_error"
end
