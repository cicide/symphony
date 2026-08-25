defmodule Mix.Tasks.Symphony.Worker.Resume do
  @moduledoc """
  Allows one healthy worker to claim jobs after maintenance. A rotated worker
  must first register successfully with its current credential generation.

      mix symphony.worker.resume --worker-id UUID --actor owner --confirm-resume
  """

  use Mix.Task

  alias SymphonyElixir.ControlPlane
  alias SymphonyElixir.ControlPlane.TaskRuntime

  @shortdoc "Resume a registered, non-revoked worker"
  @switches [worker_id: :string, actor: :string, confirm_resume: :boolean]

  @impl Mix.Task
  @spec run([String.t()]) :: :ok
  def run(args) do
    {opts, positional} = OptionParser.parse!(args, strict: @switches)

    if positional != [], do: Mix.raise("unexpected positional arguments")
    unless Keyword.get(opts, :confirm_resume, false), do: Mix.raise("--confirm-resume is required")

    worker_id = required!(opts, :worker_id)
    actor = required!(opts, :actor)
    TaskRuntime.start_repo!()

    case ControlPlane.set_worker_draining(worker_id, false, actor) do
      {:ok, worker} ->
        Mix.shell().info(
          Jason.encode!(%{
            workerId: worker.id,
            credentialGeneration: worker.credential_generation,
            draining: false
          })
        )

        :ok

      {:error, reason} ->
        Mix.raise("worker resume failed: #{safe_reason(reason)}")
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
