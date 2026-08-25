defmodule SymphonyElixir.ControlPlane.SystemStateRuntimeGuardTest do
  use ExUnit.Case, async: false

  import Ecto.Query

  alias Ecto.Adapters.SQL
  alias Ecto.Adapters.SQL.Sandbox
  alias SymphonyElixir.ControlPlane.AuditEvent
  alias SymphonyElixir.ControlPlane.Migrations
  alias SymphonyElixir.ControlPlane.Recovery
  alias SymphonyElixir.ControlPlane.SystemState
  alias SymphonyElixir.ControlPlane.SystemStateRuntimeGuard
  alias SymphonyElixir.DataCase
  alias SymphonyElixir.Repo
  alias SymphonyElixir.Slack.Client, as: SlackClient

  defmodule Sentinel do
    use GenServer

    @spec start_link(pid()) :: GenServer.on_start()
    def start_link(owner), do: GenServer.start_link(__MODULE__, owner)

    @impl true
    def init(owner) do
      send(owner, {:recovery_guard_sentinel_started, self()})
      {:ok, owner}
    end
  end

  setup do
    :ok = Sandbox.mode(Repo, :auto)
    on_exit(fn -> :ok = Sandbox.mode(Repo, :manual) end)
    :ok
  end

  test "loss of the runtime lock holder restarts every later privileged child" do
    {:ok, supervisor} =
      Supervisor.start_link(
        [
          {SystemStateRuntimeGuard, heartbeat_interval_ms: 25},
          {Sentinel, self()}
        ],
        strategy: :rest_for_one
      )

    Process.unlink(supervisor)

    on_exit(fn ->
      if Process.alive?(supervisor), do: Supervisor.stop(supervisor)
    end)

    assert_receive {:recovery_guard_sentinel_started, first_sentinel}, 5_000
    first_monitor = Process.monitor(first_sentinel)

    first_guard = Process.whereis(SystemStateRuntimeGuard)
    first_state = :sys.get_state(first_guard)
    first_guard_monitor = Process.monitor(first_guard)

    assert {:error, :control_plane_running} =
             Repo.transaction(fn -> SystemState.acquire_offline_transaction_lock!() end)

    :ok = :sys.suspend(supervisor)

    try do
      Repo.checkout(fn ->
        assert {:ok, %{rows: [[true]]}} =
                 SQL.query(Repo, "SELECT pg_terminate_backend($1)", [first_state.backend_pid])
      end)

      assert_receive {:DOWN, ^first_guard_monitor, :process, ^first_guard, _reason}, 5_000
      assert Process.alive?(first_sentinel)

      previous_runtime_mode = Application.get_env(:symphony_elixir, :runtime_mode, :legacy)
      Application.put_env(:symphony_elixir, :runtime_mode, :control_plane)

      on_exit(fn ->
        Application.put_env(:symphony_elixir, :runtime_mode, previous_runtime_mode)
      end)

      assert {:error, :system_state_runtime_lock_lost} =
               SystemState.provider_calls_allowed()

      assert {:ok, slack_client} =
               SlackClient.new("https://hooks.slack.com/services/T/B/runtime-lock-test",
                 request_fun: fn _opts ->
                   send(self(), :provider_request_started_after_runtime_lock_loss)
                   {:ok, %{status: 200}}
                 end
               )

      assert {:error, :system_state_runtime_lock_lost} =
               SlackClient.deliver(slack_client, :job_failed, %{
                 title: "runtime lock lost",
                 summary: "must fail before provider I/O"
               })

      refute_received :provider_request_started_after_runtime_lock_loss

      assert {:error, :runtime_quiescence_required} =
               Recovery.enter(first_state.fencing_epoch, "owner:runtime-lock-race-test")

      assert {:ok, state} = SystemState.fetch()
      refute state.recovery_required
    after
      :ok = :sys.resume(supervisor)
    end

    assert_receive {:DOWN, ^first_monitor, :process, ^first_sentinel, _reason}, 5_000
    assert_receive {:recovery_guard_sentinel_started, second_sentinel}, 5_000
    refute second_sentinel == first_sentinel
    assert Process.alive?(second_sentinel)

    second_guard = Process.whereis(SystemStateRuntimeGuard)
    second_state = :sys.get_state(second_guard)
    refute second_guard == first_guard
    refute second_state.holder == first_state.holder
    refute second_state.backend_pid == first_state.backend_pid
    assert second_state.runtime_instance_id == first_state.runtime_instance_id
    assert second_state.runtime_generation == first_state.runtime_generation + 1
    assert Process.alive?(second_state.holder)
  end

  test "live coordinator makes the release migration entrypoint fail closed" do
    {:ok, supervisor} =
      Supervisor.start_link(
        [{SystemStateRuntimeGuard, heartbeat_interval_ms: 25}],
        strategy: :one_for_one
      )

    Process.unlink(supervisor)

    on_exit(fn ->
      if Process.alive?(supervisor), do: Supervisor.stop(supervisor)
    end)

    assert_raise RuntimeError, ~r/control_plane_already_running/, fn ->
      Migrations.migrate()
    end

    assert {:error, :control_plane_already_running} =
             Recovery.reconcile_migration_latch(
               1,
               "owner:live-reconciliation-test",
               migration_reconciliation_confirmations()
             )
  end

  test "migration quiescence refusal releases its dedicated session lock" do
    now = DateTime.utc_now()
    {:ok, state} = SystemState.fetch()

    SystemState
    |> Repo.update_all(
      set: [
        runtime_generation: max(state.runtime_generation, 1),
        runtime_instance_id: state.runtime_instance_id || Ecto.UUID.generate(),
        runtime_backend_pid: state.runtime_backend_pid || 999_999,
        runtime_started_at: state.runtime_started_at || now,
        runtime_heartbeat_at: now,
        runtime_stopped_at: nil,
        runtime_clean_shutdown: false,
        updated_at: now
      ]
    )

    on_exit(fn ->
      stopped_at = DateTime.utc_now()

      SystemState
      |> Repo.update_all(
        set: [
          runtime_heartbeat_at: stopped_at,
          runtime_stopped_at: stopped_at,
          runtime_clean_shutdown: true,
          updated_at: stopped_at
        ]
      )
    end)

    assert_raise RuntimeError, ~r/runtime_quiescence_required/, fn ->
      Migrations.migrate()
    end

    assert_runtime_lock_available!()
  end

  test "successful migration clears its durable offline latch" do
    assert :ok = Migrations.migrate()
    assert {:ok, state} = SystemState.fetch()
    refute state.migration_in_progress
    assert is_nil(state.migration_operation_id)
    assert is_nil(state.migration_backend_pid)
    assert is_nil(state.migration_started_at)
    assert_runtime_lock_available!()
  end

  test "migration backend loss leaves a latch that refuses an immediate competing runtime" do
    test_process = self()
    reconciliation_actor = "owner:migration-reconciliation-test"

    on_exit(fn ->
      SystemState
      |> Repo.update_all(
        set: [
          migration_in_progress: false,
          migration_operation_id: nil,
          migration_backend_pid: nil,
          migration_started_at: nil,
          updated_at: DateTime.utc_now()
        ]
      )

      DataCase.delete_audit_events!(
        from(audit in AuditEvent,
          where:
            audit.actor == ^reconciliation_actor and
              audit.action == "system.migration_latch_reconciled"
        )
      )
    end)

    {runner, runner_monitor} =
      spawn_monitor(fn ->
        result =
          try do
            Migrations.run_with_runtime_lock(fn ->
              send(test_process, {:migration_body_started, self()})
              Process.sleep(:infinity)
            end)

            :unexpected_success
          rescue
            error -> {:raised, Exception.message(error)}
          catch
            kind, reason -> {kind, reason}
          end

        send(test_process, {:migration_runner_finished, self(), result})
      end)

    assert_receive {:migration_body_started, migration_process}, 5_000
    migration_monitor = Process.monitor(migration_process)

    assert {:ok, latched} = SystemState.fetch()
    assert latched.migration_in_progress
    assert is_binary(latched.migration_operation_id)
    assert is_integer(latched.migration_backend_pid)

    Repo.checkout(fn ->
      assert {:ok, %{rows: [[true]]}} =
               SQL.query(Repo, "SELECT pg_terminate_backend($1)", [
                 latched.migration_backend_pid
               ])
    end)

    spawn(fn ->
      Process.flag(:trap_exit, true)

      send(
        test_process,
        {:competing_runtime_result, SystemStateRuntimeGuard.start_link(name: :migration_race_guard_test)}
      )
    end)

    assert_receive {:competing_runtime_result, {:error, :system_migration_in_progress}}, 5_000

    assert_receive {:DOWN, ^migration_monitor, :process, ^migration_process, :killed}, 5_000

    assert_receive {:migration_runner_finished, ^runner, {:raised, message}}, 5_000
    assert message =~ "migration lock"
    assert_receive {:DOWN, ^runner_monitor, :process, ^runner, :normal}, 5_000

    assert {:ok, still_latched} = SystemState.fetch()
    assert still_latched.migration_in_progress
    assert still_latched.migration_operation_id == latched.migration_operation_id

    assert {:error, :system_fencing_epoch_mismatch} =
             Recovery.reconcile_migration_latch(
               still_latched.fencing_epoch + 1,
               reconciliation_actor,
               migration_reconciliation_confirmations()
             )

    assert {:ok, mismatch_latched} = SystemState.fetch()
    assert mismatch_latched.migration_operation_id == latched.migration_operation_id

    assert {:error, :invalid_migration_reconciliation_confirmations} =
             Recovery.reconcile_migration_latch(
               still_latched.fencing_epoch,
               reconciliation_actor,
               %{control_plane_stopped: true}
             )

    assert {:ok, reconciled} =
             Recovery.reconcile_migration_latch(
               still_latched.fencing_epoch,
               reconciliation_actor,
               migration_reconciliation_confirmations()
             )

    refute reconciled.migration_in_progress
    assert is_nil(reconciled.migration_operation_id)
    assert is_nil(reconciled.migration_backend_pid)
  end

  test "killing a dedicated lock owner disconnects the backend and releases the lock" do
    test_process = self()

    {holder, holder_monitor} =
      spawn_monitor(fn ->
        {:ok, connection} = SystemState.start_runtime_lock_connection()
        {:ok, backend_pid} = SystemState.acquire_runtime_lock(connection)
        send(test_process, {:dedicated_runtime_lock_acquired, self(), backend_pid})
        Process.sleep(:infinity)
      end)

    assert_receive {:dedicated_runtime_lock_acquired, ^holder, backend_pid}, 5_000
    assert is_integer(backend_pid)

    Process.exit(holder, :kill)
    assert_receive {:DOWN, ^holder_monitor, :process, ^holder, :killed}, 5_000

    assert_runtime_lock_available!()
  end

  defp assert_runtime_lock_available!(attempts \\ 100)

  defp assert_runtime_lock_available!(attempts) when attempts > 0 do
    {:ok, connection} = SystemState.start_runtime_lock_connection()

    case SystemState.acquire_runtime_lock(connection) do
      {:ok, _backend_pid} ->
        assert :ok = SystemState.release_runtime_lock(connection)
        GenServer.stop(connection)

      {:error, :control_plane_already_running} ->
        GenServer.stop(connection)
        Process.sleep(20)
        assert_runtime_lock_available!(attempts - 1)
    end
  end

  defp assert_runtime_lock_available!(0), do: flunk("dedicated runtime lock was not released")

  defp migration_reconciliation_confirmations do
    %{
      control_plane_stopped: true,
      schema_and_backup_reconciled: true,
      clear_migration_latch: true
    }
  end
end
