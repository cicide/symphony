defmodule SymphonyElixir.Repo.Migrations.AddOutboxDeliveryLeases do
  use Ecto.Migration

  def up do
    alter table(:outbox_events) do
      add(:lock_expires_at, :utc_datetime_usec)
      add(:dispatch_deadline_at, :utc_datetime_usec)
    end

    execute("""
    UPDATE outbox_events
    SET lock_expires_at = LEAST(
          locked_at + INTERVAL '90 seconds',
          locked_at + INTERVAL '6 minutes'
        ),
        dispatch_deadline_at = locked_at + INTERVAL '6 minutes'
    WHERE status = 'processing'
      AND locked_by IS NOT NULL
      AND locked_at IS NOT NULL
    """)

    create(index(:outbox_events, [:status, :lock_expires_at]))

    create(
      constraint(:outbox_events, :outbox_events_delivery_lease_check,
        check: """
        (status = 'processing'
          AND locked_by IS NOT NULL
          AND locked_at IS NOT NULL
          AND lock_expires_at IS NOT NULL
          AND dispatch_deadline_at IS NOT NULL
          AND locked_at < lock_expires_at
          AND lock_expires_at <= dispatch_deadline_at)
        OR
        (status <> 'processing'
          AND locked_by IS NULL
          AND locked_at IS NULL
          AND lock_expires_at IS NULL
          AND dispatch_deadline_at IS NULL)
        """
      )
    )
  end

  def down do
    drop(constraint(:outbox_events, :outbox_events_delivery_lease_check))
    drop(index(:outbox_events, [:status, :lock_expires_at]))

    alter table(:outbox_events) do
      remove(:dispatch_deadline_at)
      remove(:lock_expires_at)
    end
  end
end
