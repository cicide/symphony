defmodule SymphonyElixir.ControlPlane.Recovery do
  @moduledoc """
  Offline-only recovery state transitions guarded by the coordinator's
  PostgreSQL advisory lock.

  A recovery session records the epoch at entry. Resume is impossible until a
  later fencing epoch has been committed, which invalidates every bearer,
  worker lease, and provider-delivery claim from the restored state.
  """

  import Ecto.Query

  alias Ecto.Adapters.SQL
  alias SymphonyElixir.ControlPlane.AuditEvent
  alias SymphonyElixir.ControlPlane.Job
  alias SymphonyElixir.ControlPlane.OutboxEvent
  alias SymphonyElixir.ControlPlane.Provision
  alias SymphonyElixir.ControlPlane.SystemState
  alias SymphonyElixir.ControlPlane.Worker
  alias SymphonyElixir.Repo

  @maximum_epoch 9_223_372_036_854_775_806

  @type summary :: %{
          maintenance_mode: boolean(),
          provider_writes_disabled: boolean(),
          fencing_epoch: pos_integer(),
          expected_fencing_epoch: pos_integer() | nil,
          recovery_required: boolean(),
          recovery_started_epoch: non_neg_integer(),
          recovery_started_at: DateTime.t(),
          fencing_epoch_bumped_at: DateTime.t() | nil,
          resumed_at: DateTime.t() | nil,
          stale_worker_credentials: non_neg_integer(),
          stale_running_job_leases: non_neg_integer(),
          stale_processing_outbox_claims: non_neg_integer(),
          migration_in_progress: boolean(),
          migration_operation_id: Ecto.UUID.t() | nil,
          migration_backend_pid: pos_integer() | nil,
          migration_started_at: DateTime.t() | nil
        }

  @spec status() :: {:ok, summary()} | {:error, term()}
  def status do
    case Repo.transaction(fn -> status_in_transaction(SystemState.fetch_for_update!()) end) do
      {:ok, summary} -> {:ok, summary}
      {:error, reason} -> {:error, reason}
    end
  end

  @spec enter(pos_integer(), String.t()) :: {:ok, summary()} | {:error, term()}
  def enter(expected_epoch, actor) do
    with {:ok, actor} <- Provision.operator_actor(actor),
         :ok <- validate_epoch(expected_epoch) do
      transaction(fn -> enter_in_transaction(expected_epoch, actor) end)
    end
  end

  @spec bump_epoch(pos_integer(), String.t()) :: {:ok, summary()} | {:error, term()}
  def bump_epoch(expected_epoch, actor) do
    with {:ok, actor} <- Provision.operator_actor(actor),
         :ok <- validate_epoch(expected_epoch) do
      transaction(fn -> bump_epoch_in_transaction(expected_epoch, actor) end)
    end
  end

  @spec resume(pos_integer(), String.t()) :: {:ok, summary()} | {:error, term()}
  def resume(expected_epoch, actor) do
    with {:ok, actor} <- Provision.operator_actor(actor),
         :ok <- validate_epoch(expected_epoch) do
      transaction(fn -> resume_in_transaction(expected_epoch, actor) end)
    end
  end

  @doc """
  Clears a failed migration latch only after an operator has explicitly
  confirmed both coordinator shutdown and schema/backup reconciliation.

  This operation never infers that an abandoned migration is safe. It also
  acquires the runtime advisory lock and refuses while the recorded migration
  backend still holds that lock or an unclean runtime is not yet quiescent.
  """
  @spec reconcile_migration_latch(pos_integer(), String.t(), map()) ::
          {:ok, summary()} | {:error, term()}
  def reconcile_migration_latch(expected_epoch, actor, confirmations)
      when is_map(confirmations) do
    with {:ok, actor} <- Provision.operator_actor(actor),
         :ok <- validate_epoch(expected_epoch),
         :ok <- validate_migration_reconciliation_confirmations(confirmations) do
      with_exclusive_runtime_lock(fn connection, backend_pid ->
        reconcile_migration_latch_locked(
          expected_epoch,
          actor,
          connection,
          backend_pid
        )
      end)
    end
  end

  def reconcile_migration_latch(_expected_epoch, _actor, _confirmations),
    do: {:error, :invalid_migration_reconciliation_confirmations}

  defp enter_in_transaction(expected_epoch, actor) do
    SystemState.acquire_offline_transaction_lock!()
    state = SystemState.fetch_for_update!()
    SystemState.ensure_offline_quiescent!(state)
    ensure_epoch!(state, expected_epoch)

    if state.recovery_required, do: Repo.rollback(:recovery_already_in_progress)

    updated =
      state
      |> SystemState.changeset(%{
        maintenance_mode: true,
        provider_writes_disabled: true,
        recovery_required: true,
        recovery_started_epoch: state.fencing_epoch,
        recovery_started_at: SystemState.transaction_timestamp!(),
        fencing_epoch_bumped_at: nil,
        fencing_epoch_bumped_by: nil,
        resumed_at: nil,
        resumed_by: nil
      })
      |> update_or_rollback()

    insert_audit!(actor, "system.recovery_entered", %{
      "fencing_epoch" => updated.fencing_epoch
    })

    status_in_transaction(updated)
  end

  defp bump_epoch_in_transaction(expected_epoch, actor) do
    SystemState.acquire_offline_transaction_lock!()
    state = SystemState.fetch_for_update!()
    SystemState.ensure_offline_quiescent!(state)
    ensure_epoch!(state, expected_epoch)
    ensure_recovery_entered!(state)
    ensure_epoch_available!(state)

    next_epoch = state.fencing_epoch + 1

    updated =
      state
      |> SystemState.changeset(%{
        fencing_epoch: next_epoch,
        fencing_epoch_bumped_at: SystemState.transaction_timestamp!(),
        fencing_epoch_bumped_by: actor
      })
      |> update_or_rollback()

    insert_audit!(actor, "system.fencing_epoch_bumped", %{
      "previous_fencing_epoch" => state.fencing_epoch,
      "fencing_epoch" => next_epoch
    })

    status_in_transaction(updated)
  end

  defp ensure_recovery_entered!(state) do
    unless state.recovery_required and state.maintenance_mode and
             state.provider_writes_disabled,
           do: Repo.rollback(:recovery_entry_required)
  end

  defp ensure_epoch_available!(state) do
    if state.fencing_epoch >= @maximum_epoch,
      do: Repo.rollback(:system_fencing_epoch_exhausted)
  end

  defp resume_in_transaction(expected_epoch, actor) do
    SystemState.acquire_offline_transaction_lock!()
    state = SystemState.fetch_for_update!()
    SystemState.ensure_offline_quiescent!(state)
    ensure_epoch!(state, expected_epoch)
    ensure_recovery_required!(state)
    ensure_resume_fence!(state)

    updated =
      state
      |> SystemState.changeset(%{
        maintenance_mode: false,
        provider_writes_disabled: false,
        recovery_required: false,
        resumed_at: SystemState.transaction_timestamp!(),
        resumed_by: actor
      })
      |> update_or_rollback()

    insert_audit!(actor, "system.recovery_resumed", %{
      "fencing_epoch" => updated.fencing_epoch,
      "stale_worker_count" => stale_worker_credentials(updated.fencing_epoch),
      "stale_job_lease_count" => stale_job_leases(updated.fencing_epoch),
      "stale_outbox_claim_count" => stale_outbox_claims(updated.fencing_epoch)
    })

    status_in_transaction(updated)
  end

  defp ensure_recovery_required!(state) do
    unless state.recovery_required and state.maintenance_mode and
             state.provider_writes_disabled,
           do: Repo.rollback(:recovery_not_required)
  end

  defp ensure_resume_fence!(state) do
    if initial_activation?(state) do
      ensure_initial_activation_empty!()
    else
      ensure_offline_epoch_bumped!(state)
    end
  end

  defp ensure_offline_epoch_bumped!(state) do
    unless state.fencing_epoch > state.recovery_started_epoch and
             not is_nil(state.fencing_epoch_bumped_at),
           do: Repo.rollback(:offline_fencing_epoch_bump_required)
  end

  defp status_in_transaction(state) do
    %{
      maintenance_mode: state.maintenance_mode,
      provider_writes_disabled: state.provider_writes_disabled,
      fencing_epoch: state.fencing_epoch,
      expected_fencing_epoch: SystemState.configured_expected_epoch(),
      recovery_required: state.recovery_required,
      recovery_started_epoch: state.recovery_started_epoch,
      recovery_started_at: state.recovery_started_at,
      fencing_epoch_bumped_at: state.fencing_epoch_bumped_at,
      resumed_at: state.resumed_at,
      stale_worker_credentials: stale_worker_credentials(state.fencing_epoch),
      stale_running_job_leases: stale_job_leases(state.fencing_epoch),
      stale_processing_outbox_claims: stale_outbox_claims(state.fencing_epoch),
      migration_in_progress: state.migration_in_progress,
      migration_operation_id: state.migration_operation_id,
      migration_backend_pid: state.migration_backend_pid,
      migration_started_at: state.migration_started_at
    }
  end

  defp reconcile_migration_latch_locked(expected_epoch, actor, connection, backend_pid) do
    with {:ok, summary} <-
           Repo.transaction(fn ->
             reconcile_migration_latch_in_transaction(expected_epoch, actor, backend_pid)
           end),
         :ok <- SystemState.verify_runtime_lock(backend_pid, connection) do
      {:ok, summary}
    end
  end

  defp reconcile_migration_latch_in_transaction(expected_epoch, actor, backend_pid) do
    state = SystemState.fetch_for_update!()
    ensure_epoch!(state, expected_epoch)
    ensure_migration_reconciliation_required!(state)
    ensure_migration_backend_retired!(state, backend_pid)
    SystemState.ensure_runtime_quiescent!(state)
    now = SystemState.transaction_timestamp!()

    updated =
      state
      |> SystemState.changeset(%{
        migration_in_progress: false,
        migration_operation_id: nil,
        migration_backend_pid: nil,
        migration_started_at: nil
      })
      |> update_or_rollback()

    insert_audit!(actor, "system.migration_latch_reconciled", %{
      "migration_operation_id" => state.migration_operation_id,
      "migration_backend_pid" => state.migration_backend_pid,
      "migration_started_at" => DateTime.to_iso8601(state.migration_started_at),
      "reconciled_at" => DateTime.to_iso8601(now),
      "control_plane_stopped_confirmed" => true,
      "schema_and_backup_reconciled_confirmed" => true
    })

    status_in_transaction(updated)
  end

  defp ensure_migration_reconciliation_required!(state) do
    unless state.migration_in_progress,
      do: Repo.rollback(:migration_reconciliation_not_required)
  end

  defp ensure_migration_backend_retired!(state, backend_pid) do
    if state.migration_backend_pid == backend_pid,
      do: Repo.rollback(:migration_backend_identity_reused)

    ensure_migration_backend_lock_released!(state.migration_backend_pid)
  end

  defp ensure_migration_backend_lock_released!(backend_pid) do
    case SystemState.runtime_lock_held_by_backend(backend_pid) do
      {:ok, false} -> :ok
      {:ok, true} -> Repo.rollback(:migration_backend_still_active)
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp validate_migration_reconciliation_confirmations(%{
         control_plane_stopped: true,
         schema_and_backup_reconciled: true,
         clear_migration_latch: true
       }),
       do: :ok

  defp validate_migration_reconciliation_confirmations(_confirmations),
    do: {:error, :invalid_migration_reconciliation_confirmations}

  defp with_exclusive_runtime_lock(fun) do
    case SystemState.start_runtime_lock_connection() do
      {:ok, connection} ->
        case SystemState.acquire_runtime_lock(connection) do
          {:ok, backend_pid} ->
            try do
              with :ok <- SystemState.verify_runtime_lock(backend_pid, connection) do
                fun.(connection, backend_pid)
              end
            after
              _release_result = safe_release_runtime_lock(connection)
              stop_runtime_lock_connection(connection)
            end

          {:error, reason} ->
            stop_runtime_lock_connection(connection)
            {:error, reason}
        end

      {:error, _reason} ->
        {:error, :system_state_unavailable}
    end
  end

  defp stop_runtime_lock_connection(connection) do
    if Process.alive?(connection), do: GenServer.stop(connection, :normal, 15_000)
    :ok
  catch
    :exit, _reason -> :ok
  end

  defp safe_release_runtime_lock(connection) do
    if Process.alive?(connection), do: SystemState.release_runtime_lock(connection), else: :ok
  catch
    :exit, _reason -> :ok
  end

  defp stale_worker_credentials(epoch) do
    Repo.aggregate(from(worker in Worker, where: worker.system_fencing_epoch != ^epoch), :count)
  end

  defp stale_job_leases(epoch) do
    Repo.aggregate(
      from(job in Job,
        where: job.status == :running and job.lease_system_fencing_epoch != ^epoch
      ),
      :count
    )
  end

  defp stale_outbox_claims(epoch) do
    Repo.aggregate(
      from(event in OutboxEvent,
        where: event.status == :processing and event.lock_system_fencing_epoch != ^epoch
      ),
      :count
    )
  end

  defp initial_activation?(state) do
    state.fencing_epoch == 1 and state.recovery_started_epoch == 0 and
      state.fencing_epoch_bumped_by == "system:migration" and
      not is_nil(state.fencing_epoch_bumped_at)
  end

  defp ensure_initial_activation_empty! do
    case SQL.query(
           Repo,
           "LOCK TABLE workers, jobs, outbox_events IN SHARE MODE",
           []
         ) do
      {:ok, _result} -> :ok
      {:error, _reason} -> Repo.rollback(:system_state_unavailable)
    end

    populated? =
      Repo.exists?(from(worker in Worker, select: worker.id)) or
        Repo.exists?(from(job in Job, select: job.id)) or
        Repo.exists?(from(event in OutboxEvent, select: event.id))

    if populated?, do: Repo.rollback(:initial_activation_fencing_epoch_bump_required)
    :ok
  end

  defp ensure_epoch!(%SystemState{fencing_epoch: epoch}, epoch), do: :ok
  defp ensure_epoch!(_state, _expected_epoch), do: Repo.rollback(:system_fencing_epoch_mismatch)

  defp validate_epoch(epoch) when is_integer(epoch) and epoch > 0, do: :ok
  defp validate_epoch(_epoch), do: {:error, :invalid_system_fencing_epoch}

  defp update_or_rollback(changeset) do
    case Repo.update(changeset) do
      {:ok, record} -> record
      {:error, invalid_changeset} -> Repo.rollback(invalid_changeset)
    end
  end

  defp insert_audit!(actor, action, metadata) do
    %AuditEvent{}
    |> AuditEvent.changeset(%{
      actor: actor,
      action: action,
      target_type: "system_state",
      metadata: metadata
    })
    |> Repo.insert!()
  end

  defp transaction(fun) do
    case Repo.transaction(fun) do
      {:ok, result} -> {:ok, result}
      {:error, reason} -> {:error, reason}
    end
  end
end
