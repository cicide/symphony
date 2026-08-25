defmodule Mix.Tasks.Symphony.Worker.Drain do
  @moduledoc """
  Stops one provisioned worker from claiming new jobs without erasing its
  credential or workspace.

      mix symphony.worker.drain --worker-id UUID --actor owner --confirm-drain
  """

  use Mix.Task

  alias SymphonyElixir.ControlPlane
  alias SymphonyElixir.ControlPlane.TaskRuntime

  @shortdoc "Drain a worker before maintenance or reconciliation"
  @switches [worker_id: :string, actor: :string, confirm_drain: :boolean]

  @impl Mix.Task
  @spec run([String.t()]) :: :ok
  def run(args) do
    {opts, positional} = OptionParser.parse!(args, strict: @switches)

    if positional != [], do: Mix.raise("unexpected positional arguments")
    unless Keyword.get(opts, :confirm_drain, false), do: Mix.raise("--confirm-drain is required")

    worker_id = required!(opts, :worker_id)
    actor = required!(opts, :actor)
    TaskRuntime.start_repo!()

    case ControlPlane.set_worker_draining(worker_id, true, actor) do
      {:ok, worker} ->
        Mix.shell().info(
          Jason.encode!(%{
            workerId: worker.id,
            credentialGeneration: worker.credential_generation,
            draining: true
          })
        )

        :ok

      {:error, reason} ->
        Mix.raise("worker drain failed: #{safe_reason(reason)}")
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
