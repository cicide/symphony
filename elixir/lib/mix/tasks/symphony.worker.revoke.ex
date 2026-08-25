defmodule Mix.Tasks.Symphony.Worker.Revoke do
  @moduledoc """
  Revokes one worker bearer and fences its active runs.

  This is an owner-approved credential lifecycle operation:

      mix symphony.worker.revoke --worker-id UUID --actor owner --confirm-revoke
  """

  use Mix.Task

  alias SymphonyElixir.ControlPlane
  alias SymphonyElixir.ControlPlane.TaskRuntime

  @shortdoc "Revoke a worker credential and fence its runs"
  @switches [worker_id: :string, actor: :string, confirm_revoke: :boolean]

  @impl Mix.Task
  @spec run([String.t()]) :: :ok
  def run(args) do
    {opts, positional} = OptionParser.parse!(args, strict: @switches)

    if positional != [], do: Mix.raise("unexpected positional arguments")
    unless Keyword.get(opts, :confirm_revoke, false), do: Mix.raise("--confirm-revoke is required")

    worker_id = required!(opts, :worker_id)
    actor = required!(opts, :actor)
    TaskRuntime.start_repo!()

    case ControlPlane.revoke_worker_credential(worker_id, actor) do
      {:ok, result} ->
        Mix.shell().info(
          Jason.encode!(%{
            workerId: result.worker.id,
            credentialGeneration: result.worker.credential_generation,
            fencedJobs: result.fenced_jobs,
            revoked: true
          })
        )

        :ok

      {:error, reason} ->
        Mix.raise("worker credential revocation failed: #{safe_reason(reason)}")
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
