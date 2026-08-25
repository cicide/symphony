defmodule SymphonyElixir.Repo.Migrations.RequireInitialWorkerRegistration do
  use Ecto.Migration

  def up do
    alter table(:workers) do
      modify(:registered_credential_generation, :integer,
        null: true,
        default: nil,
        from: {:integer, null: false, default: 1}
      )
    end

    drop(constraint(:workers, :workers_registered_credential_generation_check))

    execute("""
    UPDATE workers
    SET draining = TRUE,
        registered_credential_generation = NULL
    WHERE status = 'offline'
      AND last_heartbeat_at IS NULL
    """)

    alter table(:workers) do
      modify(:draining, :boolean,
        null: false,
        default: true,
        from: {:boolean, null: false, default: false}
      )
    end

    create(
      constraint(:workers, :workers_registered_credential_generation_check,
        check: "registered_credential_generation IS NULL OR (registered_credential_generation > 0 AND registered_credential_generation <= credential_generation)"
      )
    )

    create(constraint(:workers, :workers_pending_registration_draining_check, check: "registered_credential_generation IS NOT NULL OR draining"))
  end

  def down do
    raise "rollback is unsafe: pending worker registrations cannot be reconstructed as registered credentials"
  end
end
