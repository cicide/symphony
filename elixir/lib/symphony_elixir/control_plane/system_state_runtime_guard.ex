defmodule SymphonyElixir.ControlPlane.SystemStateRuntimeGuard do
  @moduledoc """
  Holds the PostgreSQL advisory lock that makes recovery mutations offline-only
  and verifies the singleton system state before any HTTP or integration child
  starts.
  """

  use GenServer

  require Logger

  alias SymphonyElixir.ControlPlane.SystemState

  @startup_timeout_ms 15_000
  @shutdown_timeout_ms 5_000
  @default_lock_verification_interval_ms 1_000
  @default_runtime_heartbeat_interval_ms 30_000

  @doc false
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts) do
    opts = Keyword.put_new_lazy(opts, :runtime_instance_id, &Ecto.UUID.generate/0)

    %{
      id: Keyword.get(opts, :name, __MODULE__),
      start: {__MODULE__, :start_link, [opts]},
      restart: :permanent,
      shutdown: @startup_timeout_ms,
      type: :worker
    }
  end

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    parent = self()
    expected_epoch = Keyword.get(opts, :expected_epoch, SystemState.configured_expected_epoch())
    runtime_instance_id = Keyword.get_lazy(opts, :runtime_instance_id, &Ecto.UUID.generate/0)

    lock_verification_interval_ms =
      Keyword.get(
        opts,
        :heartbeat_interval_ms,
        @default_lock_verification_interval_ms
      )

    runtime_heartbeat_interval_ms =
      Keyword.get(
        opts,
        :runtime_heartbeat_interval_ms,
        @default_runtime_heartbeat_interval_ms
      )

    if not valid_interval?(lock_verification_interval_ms) or
         not valid_interval?(runtime_heartbeat_interval_ms) do
      {:stop, :invalid_system_state_heartbeat_interval}
    else
      start_holder(
        parent,
        expected_epoch,
        runtime_instance_id,
        lock_verification_interval_ms,
        runtime_heartbeat_interval_ms
      )
    end
  end

  defp start_holder(
         parent,
         expected_epoch,
         runtime_instance_id,
         lock_verification_interval_ms,
         runtime_heartbeat_interval_ms
       ) do
    holder =
      spawn_link(fn ->
        hold_runtime_lock(
          parent,
          expected_epoch,
          runtime_instance_id,
          lock_verification_interval_ms,
          runtime_heartbeat_interval_ms
        )
      end)

    receive do
      {:system_state_runtime_ready, ^holder, backend_pid, state} ->
        log_startup_state(state)

        {:ok,
         %{
           holder: holder,
           backend_pid: backend_pid,
           fencing_epoch: state.fencing_epoch,
           runtime_instance_id: state.runtime_instance_id,
           runtime_generation: state.runtime_generation
         }}

      {:system_state_runtime_failed, ^holder, reason} ->
        {:stop, reason}

      {:EXIT, ^holder, reason} ->
        {:stop, {:system_state_runtime_guard_failed, reason}}
    after
      @startup_timeout_ms ->
        Process.exit(holder, :kill)
        {:stop, :system_state_runtime_guard_timeout}
    end
  end

  @impl true
  def handle_info({:EXIT, holder, reason}, %{holder: holder} = state) do
    {:stop, {:system_state_runtime_lock_lost, reason}, state}
  end

  @impl true
  def terminate(reason, %{holder: holder}) when is_pid(holder) do
    release_holder(holder, reason == :shutdown)
    :ok
  end

  def terminate(_reason, _state), do: :ok

  defp hold_runtime_lock(
         parent,
         expected_epoch,
         runtime_instance_id,
         lock_verification_interval_ms,
         runtime_heartbeat_interval_ms
       ) do
    case SystemState.start_runtime_lock_connection() do
      {:ok, connection} ->
        case SystemState.acquire_runtime_lock(connection) do
          {:ok, backend_pid} ->
            start_locked_runtime(
              parent,
              connection,
              backend_pid,
              expected_epoch,
              runtime_instance_id,
              lock_verification_interval_ms,
              runtime_heartbeat_interval_ms
            )

          {:error, reason} ->
            stop_connection(connection)
            send(parent, {:system_state_runtime_failed, self(), reason})
        end

      {:error, _reason} ->
        send(parent, {:system_state_runtime_failed, self(), :system_state_unavailable})
    end
  end

  defp start_locked_runtime(
         parent,
         connection,
         backend_pid,
         expected_epoch,
         runtime_instance_id,
         lock_verification_interval_ms,
         runtime_heartbeat_interval_ms
       ) do
    case SystemState.claim_runtime(runtime_instance_id, backend_pid, expected_epoch) do
      {:ok, state} ->
        send(parent, {:system_state_runtime_ready, self(), backend_pid, state})

        next_runtime_heartbeat =
          System.monotonic_time(:millisecond) + runtime_heartbeat_interval_ms

        case hold_lock_loop(
               connection,
               backend_pid,
               state.runtime_instance_id,
               state.runtime_generation,
               lock_verification_interval_ms,
               runtime_heartbeat_interval_ms,
               next_runtime_heartbeat
             ) do
          {:release, owner, release_ref, clean_shutdown?} ->
            result =
              release_runtime(
                state.runtime_instance_id,
                state.runtime_generation,
                backend_pid,
                clean_shutdown?,
                connection
              )

            send(owner, {:system_state_runtime_released, self(), release_ref, result})
            stop_connection(connection)

          {:error, reason} ->
            _result = SystemState.release_runtime_lock(connection)
            stop_connection(connection)
            exit({:system_state_runtime_lock_lost, reason})
        end

      {:error, reason} ->
        _result = SystemState.release_runtime_lock(connection)
        stop_connection(connection)
        send(parent, {:system_state_runtime_failed, self(), reason})
        {:error, reason}
    end
  end

  defp hold_lock_loop(
         connection,
         backend_pid,
         runtime_instance_id,
         runtime_generation,
         lock_verification_interval_ms,
         runtime_heartbeat_interval_ms,
         next_runtime_heartbeat
       ) do
    receive do
      {:release_system_state_runtime_lock, owner, release_ref, clean_shutdown?} ->
        {:release, owner, release_ref, clean_shutdown?}
    after
      lock_verification_interval_ms ->
        verify_and_heartbeat(
          connection,
          backend_pid,
          runtime_instance_id,
          runtime_generation,
          lock_verification_interval_ms,
          runtime_heartbeat_interval_ms,
          next_runtime_heartbeat
        )
    end
  end

  defp verify_and_heartbeat(
         connection,
         backend_pid,
         runtime_instance_id,
         runtime_generation,
         lock_verification_interval_ms,
         runtime_heartbeat_interval_ms,
         next_runtime_heartbeat
       ) do
    now = System.monotonic_time(:millisecond)

    result =
      if now >= next_runtime_heartbeat do
        SystemState.heartbeat_runtime(
          runtime_instance_id,
          runtime_generation,
          backend_pid,
          connection
        )
      else
        SystemState.verify_runtime_lock(backend_pid, connection)
      end

    case result do
      :ok ->
        next_runtime_heartbeat =
          if now >= next_runtime_heartbeat do
            now + runtime_heartbeat_interval_ms
          else
            next_runtime_heartbeat
          end

        hold_lock_loop(
          connection,
          backend_pid,
          runtime_instance_id,
          runtime_generation,
          lock_verification_interval_ms,
          runtime_heartbeat_interval_ms,
          next_runtime_heartbeat
        )

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp release_runtime(
         runtime_instance_id,
         runtime_generation,
         backend_pid,
         true,
         connection
       ) do
    case SystemState.clean_shutdown_runtime(
           runtime_instance_id,
           runtime_generation,
           backend_pid,
           connection
         ) do
      :ok -> SystemState.release_runtime_lock(connection)
      {:error, _reason} = error -> error
    end
  end

  defp release_runtime(
         _runtime_instance_id,
         _runtime_generation,
         _backend_pid,
         false,
         connection
       ),
       do: SystemState.release_runtime_lock(connection)

  defp stop_connection(connection) do
    if Process.alive?(connection), do: GenServer.stop(connection, :normal, @shutdown_timeout_ms)
    :ok
  catch
    :exit, _reason -> :ok
  end

  defp release_holder(holder, clean_shutdown?) do
    if Process.alive?(holder) do
      release_ref = make_ref()

      send(
        holder,
        {:release_system_state_runtime_lock, self(), release_ref, clean_shutdown?}
      )

      receive do
        {:system_state_runtime_released, ^holder, ^release_ref, :ok} ->
          :ok

        {:system_state_runtime_released, ^holder, ^release_ref, {:error, reason}} ->
          Logger.error("System state runtime lock release failed: #{inspect(reason)}")
      after
        @shutdown_timeout_ms ->
          Process.exit(holder, :kill)
      end
    end
  end

  defp valid_interval?(interval), do: is_integer(interval) and interval > 0

  defp log_startup_state(state) do
    Logger.info(
      "System state loaded fencing_epoch=#{state.fencing_epoch} " <>
        "maintenance_mode=#{state.maintenance_mode} " <>
        "provider_writes_disabled=#{state.provider_writes_disabled} " <>
        "recovery_required=#{state.recovery_required}"
    )
  end
end
