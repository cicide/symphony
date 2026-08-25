defmodule SymphonyElixir.Repo.Migrations.RequireApprovalExpiration do
  use Ecto.Migration

  def up do
    execute("""
    UPDATE approval_requests
    SET expires_at = COALESCE(inserted_at + INTERVAL '15 minutes', NOW())
    WHERE expires_at IS NULL
    """)

    alter table(:approval_requests) do
      modify(:expires_at, :utc_datetime_usec, null: false)
    end
  end

  def down do
    alter table(:approval_requests) do
      modify(:expires_at, :utc_datetime_usec, null: true)
    end
  end
end
