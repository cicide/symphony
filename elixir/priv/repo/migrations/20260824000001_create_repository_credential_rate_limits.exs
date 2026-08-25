defmodule SymphonyElixir.Repo.Migrations.CreateRepositoryCredentialRateLimits do
  use Ecto.Migration

  def change do
    create table(:repository_credential_rate_limits, primary_key: false) do
      add(:id, :binary_id, primary_key: true)
      add(:run_id, references(:runs, type: :binary_id, on_delete: :delete_all), null: false)
      add(:purpose, :string, null: false)
      add(:window_started_at, :utc_datetime_usec, null: false)
      add(:request_count, :integer, null: false, default: 0)

      timestamps(type: :utc_datetime_usec)
    end

    create(unique_index(:repository_credential_rate_limits, [:run_id, :purpose]))

    create(
      constraint(
        :repository_credential_rate_limits,
        :repository_credential_rate_limits_purpose_check,
        check: "purpose IN ('fetch', 'push')"
      )
    )

    create(
      constraint(
        :repository_credential_rate_limits,
        :repository_credential_rate_limits_request_count_check,
        check: "request_count >= 0"
      )
    )
  end
end
