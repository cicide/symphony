defmodule SymphonyElixir.Repo.Migrations.AddSystemRecoveryFencing do
  use Ecto.Migration

  def up do
    create table(:system_state, primary_key: false) do
      add(:id, :smallint, primary_key: true)
      add(:maintenance_mode, :boolean, null: false, default: true)
      add(:provider_writes_disabled, :boolean, null: false, default: true)
      add(:fencing_epoch, :bigint, null: false)
      add(:recovery_required, :boolean, null: false, default: true)
      add(:recovery_started_epoch, :bigint, null: false)
      add(:recovery_started_at, :utc_datetime_usec, null: false)
      add(:fencing_epoch_bumped_at, :utc_datetime_usec)
      add(:fencing_epoch_bumped_by, :string)
      add(:resumed_at, :utc_datetime_usec)
      add(:resumed_by, :string)
      add(:runtime_generation, :bigint, null: false, default: 0)
      add(:runtime_instance_id, :uuid)
      add(:runtime_backend_pid, :integer)
      add(:runtime_started_at, :utc_datetime_usec)
      add(:runtime_heartbeat_at, :utc_datetime_usec)
      add(:runtime_stopped_at, :utc_datetime_usec)
      add(:runtime_clean_shutdown, :boolean, null: false, default: true)
      add(:migration_in_progress, :boolean, null: false, default: false)
      add(:migration_operation_id, :uuid)
      add(:migration_backend_pid, :integer)
      add(:migration_started_at, :utc_datetime_usec)

      timestamps(type: :utc_datetime_usec)
    end

    create(constraint(:system_state, :system_state_singleton_check, check: "id = 1"))
    create(constraint(:system_state, :system_state_fencing_epoch_check, check: "fencing_epoch > 0"))

    create(constraint(:system_state, :system_state_recovery_epoch_check, check: "recovery_started_epoch >= 0 AND recovery_started_epoch <= fencing_epoch"))

    create(constraint(:system_state, :system_state_maintenance_provider_check, check: "NOT maintenance_mode OR provider_writes_disabled"))

    create(constraint(:system_state, :system_state_recovery_mode_check, check: "NOT recovery_required OR (maintenance_mode AND provider_writes_disabled)"))

    create(constraint(:system_state, :system_state_runtime_generation_check, check: "runtime_generation >= 0"))

    create(
      constraint(:system_state, :system_state_runtime_latch_check,
        check:
          "(runtime_generation = 0 AND runtime_instance_id IS NULL " <>
            "AND runtime_backend_pid IS NULL AND runtime_started_at IS NULL " <>
            "AND runtime_heartbeat_at IS NULL AND runtime_stopped_at IS NULL " <>
            "AND runtime_clean_shutdown) OR " <>
            "(runtime_generation > 0 AND runtime_instance_id IS NOT NULL " <>
            "AND runtime_backend_pid > 0 AND runtime_started_at IS NOT NULL " <>
            "AND runtime_heartbeat_at IS NOT NULL AND " <>
            "((runtime_clean_shutdown AND runtime_stopped_at IS NOT NULL) OR " <>
            "(NOT runtime_clean_shutdown AND runtime_stopped_at IS NULL)))"
      )
    )

    create(
      constraint(:system_state, :system_state_migration_latch_check,
        check:
          "(NOT migration_in_progress AND migration_operation_id IS NULL " <>
            "AND migration_backend_pid IS NULL AND migration_started_at IS NULL) OR " <>
            "(migration_in_progress AND migration_operation_id IS NOT NULL " <>
            "AND migration_backend_pid > 0 AND migration_started_at IS NOT NULL)"
      )
    )

    execute("""
    INSERT INTO system_state (
      id,
      maintenance_mode,
      provider_writes_disabled,
      fencing_epoch,
      recovery_required,
      recovery_started_epoch,
      recovery_started_at,
      fencing_epoch_bumped_at,
      fencing_epoch_bumped_by,
      inserted_at,
      updated_at
    )
    VALUES (1, TRUE, TRUE, 1, TRUE, 0, NOW(), NOW(), 'system:migration', NOW(), NOW())
    """)

    alter table(:workers) do
      add(:system_fencing_epoch, :bigint, null: false, default: 1)
    end

    create(constraint(:workers, :workers_system_fencing_epoch_check, check: "system_fencing_epoch > 0"))

    alter table(:jobs) do
      add(:lease_system_fencing_epoch, :bigint, null: false, default: 0)
    end

    execute("""
    UPDATE jobs
    SET lease_system_fencing_epoch = 1
    WHERE lease_owner IS NOT NULL
    """)

    create(
      constraint(:jobs, :jobs_lease_system_fencing_epoch_check,
        check:
          "(lease_owner IS NULL AND lease_system_fencing_epoch = 0) OR " <>
            "(lease_owner IS NOT NULL AND lease_system_fencing_epoch > 0)"
      )
    )

    alter table(:outbox_events) do
      add(:lock_system_fencing_epoch, :bigint)
    end

    execute("""
    UPDATE outbox_events
    SET lock_system_fencing_epoch = 1
    WHERE status = 'processing'
    """)

    create(
      constraint(:outbox_events, :outbox_events_system_fencing_epoch_check,
        check:
          "(status = 'processing' AND lock_system_fencing_epoch IS NOT NULL " <>
            "AND lock_system_fencing_epoch > 0) OR " <>
            "(status <> 'processing' AND lock_system_fencing_epoch IS NULL)"
      )
    )
  end

  def down do
    drop(constraint(:outbox_events, :outbox_events_system_fencing_epoch_check))

    alter table(:outbox_events) do
      remove(:lock_system_fencing_epoch)
    end

    drop(constraint(:jobs, :jobs_lease_system_fencing_epoch_check))

    alter table(:jobs) do
      remove(:lease_system_fencing_epoch)
    end

    drop(constraint(:workers, :workers_system_fencing_epoch_check))

    alter table(:workers) do
      remove(:system_fencing_epoch)
    end

    drop(table(:system_state))
  end
end
