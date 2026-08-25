defmodule Mix.Tasks.Symphony.Worker.Rotate do
  @moduledoc """
  Replaces one worker bearer and prints the new credential exactly once.

  This secret update requires the owner's explicit approval:

      mix symphony.worker.rotate --worker-id UUID --actor owner --confirm-secret-update
  """

  use Mix.Task

  alias SymphonyElixir.ControlPlane
  alias SymphonyElixir.ControlPlane.TaskRuntime

  @shortdoc "Rotate a worker credential and leave the worker drained"
  @switches [worker_id: :string, actor: :string, confirm_secret_update: :boolean]

  @impl Mix.Task
  @spec run([String.t()]) :: :ok
  def run(args) do
    {opts, positional} = OptionParser.parse!(args, strict: @switches)

    if positional != [], do: Mix.raise("unexpected positional arguments")

    unless Keyword.get(opts, :confirm_secret_update, false),
      do: Mix.raise("--confirm-secret-update is required")

    worker_id = required!(opts, :worker_id)
    actor = required!(opts, :actor)
    TaskRuntime.start_repo!()

    case ControlPlane.rotate_worker_credential(worker_id, actor) do
      {:ok, result} ->
        Mix.shell().info(
          Jason.encode!(%{
            workerId: result.worker.id,
            credentialGeneration: result.worker.credential_generation,
            credential: result.credential,
            fencedJobs: result.fenced_jobs,
            draining: true,
            warning: "Store this credential on the intended worker; it will not be shown again."
          })
        )

        :ok

      {:error, reason} ->
        Mix.raise("worker credential rotation failed: #{safe_reason(reason)}")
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

  defp safe_reason(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp safe_reason(%Ecto.Changeset{}), do: "constraint_violation"
  defp safe_reason(_reason), do: "control_plane_error"
end
