defmodule SymphonyElixir.Repo.Migrations.AddJobReconciliationRequired do
  use Ecto.Migration

  def up do
    drop(constraint(:jobs, :jobs_status_check))

    create(
      constraint(:jobs, :jobs_status_check,
        check:
          "status IN ('queued', 'reserved', 'running', 'reconciliation_required', " <>
            "'succeeded', 'failed', 'canceled')"
      )
    )
  end

  def down do
    execute("""
    UPDATE jobs
       SET status = 'failed',
           last_error = 'lease_expired_reconciliation_required'
     WHERE status = 'reconciliation_required'
    """)

    drop(constraint(:jobs, :jobs_status_check))

    create(constraint(:jobs, :jobs_status_check, check: "status IN ('queued', 'reserved', 'running', 'succeeded', 'failed', 'canceled')"))
  end
end
