defmodule SymphonyElixir.ControlPlane.Migrations do
  @moduledoc """
  Release-safe entrypoint for applying all pending PostgreSQL migrations.
  """

  alias SymphonyElixir.ControlPlane.SystemState
  alias SymphonyElixir.Repo

  @lock_startup_timeout_ms 15_000
  @lock_verification_interval_ms 1_000

  @spec migrate() :: :ok
  def migrate do
    migrations_path = Application.app_dir(:symphony_elixir, "priv/repo/migrations")

    {:ok, _versions, _started_apps} =
      Ecto.Migrator.with_repo(Repo, fn repo ->
        run_with_runtime_lock(fn ->
          Ecto.Migrator.run(repo, migrations_path, :up, all: true)
        end)
      end)

    :ok
  end

  @doc false
  @spec run_with_runtime_lock((-> term())) :: term()
  def run_with_runtime_lock(migration_fun) when is_function(migration_fun, 0) do
    owner = self()
    {holder, holder_monitor} = spawn_monitor(fn -> hold_runtime_lock(owner) end)

    receive do
      {:migration_runtime_lock_ready, ^holder} ->
        run_while_lock_held(migration_fun, holder, holder_monitor)

      {:migration_runtime_lock_failed, ^holder, reason} ->
        await_holder_down(holder_monitor)
        raise "refusing PostgreSQL migration: #{inspect(reason)}"

      {:DOWN, ^holder_monitor, :process, ^holder, reason} ->
        raise "PostgreSQL migration lock holder exited during startup: #{inspect(reason)}"
    after
      @lock_startup_timeout_ms ->
        Process.exit(holder, :kill)
        await_holder_down(holder_monitor)
        raise "timed out acquiring PostgreSQL migration runtime lock"
    end
  end

  defp hold_runtime_lock(owner) do
    owner_monitor = Process.monitor(owner)

    case SystemState.start_runtime_lock_connection() do
      {:ok, connection} ->
        try do
          case SystemState.acquire_runtime_lock(connection) do
            {:ok, backend_pid} ->
              case begin_locked_migration(connection, backend_pid) do
                {:ok, operation_id} ->
                  send(owner, {:migration_runtime_lock_ready, self()})

                  hold_runtime_lock_loop(
                    owner,
                    owner_monitor,
                    connection,
                    backend_pid,
                    operation_id,
                    nil
                  )

                {:error, reason} ->
                  _release_result = SystemState.release_runtime_lock(connection)
                  send(owner, {:migration_runtime_lock_failed, self(), reason})
              end

            {:error, reason} ->
              send(owner, {:migration_runtime_lock_failed, self(), reason})
          end
        after
          stop_connection(connection)
        end

      {:error, _reason} ->
        send(owner, {:migration_runtime_lock_failed, self(), :system_state_unavailable})
    end
  end

  defp begin_locked_migration(connection, backend_pid) do
    with {:ok, operation_id} <- SystemState.begin_migration_operation(backend_pid),
         :ok <- SystemState.verify_runtime_lock(backend_pid, connection) do
      {:ok, operation_id}
    end
  end

  defp hold_runtime_lock_loop(
         owner,
         owner_monitor,
         connection,
         backend_pid,
         operation_id,
         migration
       ) do
    receive do
      {:register_migration_process, ^owner, registration_ref, migration_process} ->
        send(owner, {:migration_process_registered, self(), registration_ref})

        hold_runtime_lock_loop(
          owner,
          owner_monitor,
          connection,
          backend_pid,
          operation_id,
          migration_process
        )

      {:release_migration_runtime_lock, ^owner, release_ref, migration_succeeded?} ->
        result =
          finish_locked_migration(
            operation_id,
            backend_pid,
            connection,
            migration_succeeded?
          )

        send(owner, {:migration_runtime_lock_released, self(), release_ref, result})
        result

      {:DOWN, ^owner_monitor, :process, ^owner, _reason} ->
        stop_migration(migration)
        SystemState.release_runtime_lock(connection)
    after
      @lock_verification_interval_ms ->
        case SystemState.verify_runtime_lock(backend_pid, connection) do
          :ok ->
            hold_runtime_lock_loop(
              owner,
              owner_monitor,
              connection,
              backend_pid,
              operation_id,
              migration
            )

          {:error, reason} ->
            stop_migration(migration)
            send(owner, {:migration_runtime_lock_failed, self(), reason})
            {:error, reason}
        end
    end
  end

  defp finish_locked_migration(_operation_id, _backend_pid, connection, false),
    do: SystemState.release_runtime_lock(connection)

  defp finish_locked_migration(operation_id, backend_pid, connection, true) do
    case SystemState.complete_migration_operation(operation_id, backend_pid, connection) do
      :ok -> SystemState.release_runtime_lock(connection)
      {:error, _reason} = error -> error
    end
  end

  defp run_while_lock_held(migration_fun, holder, holder_monitor) do
    owner = self()

    {migration, migration_monitor} =
      spawn_monitor(fn ->
        owner_monitor = Process.monitor(owner)

        receive do
          {:start_registered_migration, ^owner} ->
            Process.demonitor(owner_monitor, [:flush])

            result =
              try do
                {:ok, migration_fun.()}
              catch
                kind, reason -> {kind, reason, __STACKTRACE__}
              end

            send(owner, {:migration_finished, self(), result})

          {:DOWN, ^owner_monitor, :process, ^owner, _reason} ->
            :ok
        end
      end)

    register_migration!(holder, holder_monitor, migration, migration_monitor)
    send(migration, {:start_registered_migration, owner})

    receive do
      {:migration_finished, ^migration, result} ->
        await_migration_down(migration_monitor)
        release_holder!(holder, holder_monitor, match?({:ok, _result}, result))
        unwrap_migration_result(result)

      {:migration_runtime_lock_failed, ^holder, reason} ->
        Process.exit(migration, :kill)
        await_migration_down(migration_monitor)
        await_holder_down(holder_monitor)
        raise "PostgreSQL migration runtime lock was lost: #{inspect(reason)}"

      {:DOWN, ^holder_monitor, :process, ^holder, reason} ->
        Process.exit(migration, :kill)
        await_migration_down(migration_monitor)
        raise "PostgreSQL migration lock holder exited: #{inspect(reason)}"

      {:DOWN, ^migration_monitor, :process, ^migration, reason} ->
        release_holder!(holder, holder_monitor, false)
        raise "PostgreSQL migration process exited: #{inspect(reason)}"
    end
  end

  defp register_migration!(holder, holder_monitor, migration, migration_monitor) do
    registration_ref = make_ref()

    send(
      holder,
      {:register_migration_process, self(), registration_ref, migration}
    )

    receive do
      {:migration_process_registered, ^holder, ^registration_ref} ->
        :ok

      {:migration_runtime_lock_failed, ^holder, reason} ->
        Process.exit(migration, :kill)
        await_migration_down(migration_monitor)
        await_holder_down(holder_monitor)
        raise "PostgreSQL migration runtime lock was lost: #{inspect(reason)}"

      {:DOWN, ^holder_monitor, :process, ^holder, reason} ->
        Process.exit(migration, :kill)
        await_migration_down(migration_monitor)
        raise "PostgreSQL migration lock holder exited: #{inspect(reason)}"

      {:DOWN, ^migration_monitor, :process, ^migration, reason} ->
        release_holder!(holder, holder_monitor, false)
        raise "PostgreSQL migration process exited before registration: #{inspect(reason)}"
    after
      @lock_startup_timeout_ms ->
        Process.exit(migration, :kill)
        await_migration_down(migration_monitor)
        release_holder!(holder, holder_monitor, false)
        raise "timed out registering PostgreSQL migration process"
    end
  end

  defp release_holder!(holder, holder_monitor, migration_succeeded?) do
    release_ref = make_ref()

    send(
      holder,
      {:release_migration_runtime_lock, self(), release_ref, migration_succeeded?}
    )

    receive do
      {:migration_runtime_lock_released, ^holder, ^release_ref, :ok} ->
        await_holder_down(holder_monitor)

      {:migration_runtime_lock_released, ^holder, ^release_ref, {:error, reason}} ->
        await_holder_down(holder_monitor)
        raise "PostgreSQL migration runtime lock release failed: #{inspect(reason)}"

      {:DOWN, ^holder_monitor, :process, ^holder, reason} ->
        raise "PostgreSQL migration lock holder exited before release: #{inspect(reason)}"
    after
      @lock_startup_timeout_ms ->
        Process.exit(holder, :kill)
        await_holder_down(holder_monitor)
        raise "timed out releasing PostgreSQL migration runtime lock"
    end
  end

  defp unwrap_migration_result({:ok, result}), do: result

  defp unwrap_migration_result({kind, reason, stacktrace}) do
    :erlang.raise(kind, reason, stacktrace)
  end

  defp await_holder_down(holder_monitor) do
    receive do
      {:DOWN, ^holder_monitor, :process, _holder, _reason} -> :ok
    after
      @lock_startup_timeout_ms -> :ok
    end
  end

  defp await_migration_down(migration_monitor) do
    receive do
      {:DOWN, ^migration_monitor, :process, _migration, _reason} -> :ok
    after
      @lock_startup_timeout_ms -> :ok
    end
  end

  defp stop_migration(nil), do: :ok

  defp stop_migration(migration) do
    if Process.alive?(migration) do
      migration_monitor = Process.monitor(migration)
      Process.exit(migration, :kill)
      await_migration_down(migration_monitor)
    end

    :ok
  end

  defp stop_connection(connection) do
    if Process.alive?(connection), do: GenServer.stop(connection, :normal, @lock_startup_timeout_ms)
    :ok
  catch
    :exit, _reason -> :ok
  end
end
