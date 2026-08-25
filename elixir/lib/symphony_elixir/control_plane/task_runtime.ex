defmodule SymphonyElixir.ControlPlane.TaskRuntime do
  @moduledoc """
  Boots only the database dependencies needed by explicit operator Mix tasks.

  The running coordinator already owns the HTTP port, so administrative tasks
  must not start the complete supervision tree in a second BEAM instance.
  """

  alias SymphonyElixir.Repo

  @spec start_repo!() :: :ok
  def start_repo! do
    Mix.Task.run("app.config")

    case Application.ensure_all_started(:ecto_sql) do
      {:ok, _applications} -> :ok
      {:error, _reason} -> Mix.raise("control-plane task startup failed: dependency_start_failed")
    end

    case Repo.start_link(pool_size: 2) do
      {:ok, _pid} -> :ok
      {:error, {:already_started, _pid}} -> :ok
      {:error, _reason} -> Mix.raise("control-plane task startup failed: repository_start_failed")
    end
  end
end
