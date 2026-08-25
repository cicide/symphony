defmodule Mix.Tasks.Symphony.Recovery.Support do
  @moduledoc false

  alias SymphonyElixir.Repo

  @spec with_repo((-> term())) :: term() | no_return()
  def with_repo(fun) when is_function(fun, 0) do
    Mix.Task.run("app.config")

    case Ecto.Migrator.with_repo(Repo, fn _repo -> fun.() end) do
      {:ok, result, _started_apps} -> result
      {:error, reason} -> Mix.raise("Recovery database connection failed: #{format_error(reason)}")
    end
  end

  @spec parse_epoch(String.t() | nil) :: pos_integer() | no_return()
  def parse_epoch(value) when is_binary(value) do
    case Integer.parse(value) do
      {epoch, ""} when epoch > 0 -> epoch
      _error -> Mix.raise("--expected-epoch must be a positive integer")
    end
  end

  def parse_epoch(_value), do: Mix.raise("--expected-epoch is required")

  @spec require_actor(String.t() | nil) :: String.t() | no_return()
  def require_actor(actor) when is_binary(actor) and actor != "", do: actor
  def require_actor(_actor), do: Mix.raise("--actor is required")

  @spec require_confirmation(keyword(), atom(), String.t()) :: :ok | no_return()
  def require_confirmation(opts, key, flag) do
    if Keyword.get(opts, key) == true,
      do: :ok,
      else: Mix.raise("#{flag} is required")
  end

  @spec print_result({:ok, map()} | {:error, term()}) :: :ok | no_return()
  def print_result({:ok, summary}) do
    Mix.shell().info(Jason.encode!(summary))
    :ok
  end

  def print_result({:error, reason}), do: Mix.raise("Recovery operation refused: #{format_error(reason)}")

  defp format_error(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp format_error(%Ecto.Changeset{}), do: "invalid_system_state"
  defp format_error(_reason), do: "database_operation_failed"
end
