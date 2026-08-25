defmodule SymphonyElixir.Repo.Migrations.CreateManualReservations do
  use Ecto.Migration

  def up do
    drop(constraint(:jobs, :jobs_status_check))

    create(constraint(:jobs, :jobs_status_check, check: "status IN ('queued', 'reserved', 'running', 'succeeded', 'failed', 'canceled')"))

    create table(:manual_reservations, primary_key: false) do
      add(:id, :binary_id, primary_key: true)
      add(:job_id, references(:jobs, type: :binary_id, on_delete: :delete_all), null: false)

      add(:repository_id, references(:repositories, type: :binary_id, on_delete: :restrict), null: false)

      add(:attempt_number, :integer, null: false)
      add(:operator, :string, null: false)
      add(:status, :string, null: false, default: "active")
      add(:job_input_digest, :string, null: false)
      add(:repository_full_name, :string, null: false)
      add(:github_repository_id, :bigint, null: false)
      add(:base_branch, :string, null: false)
      add(:base_sha, :string, null: false)
      add(:branch, :string, null: false)
      add(:pull_request_title, :string, null: false)
      add(:pull_request_body, :text, null: false)
      add(:expires_at, :utc_datetime_usec, null: false)
      add(:handoff, :map, null: false, default: %{})
      add(:handoff_digest, :string)
      add(:submitted_commit_sha, :string)
      add(:pull_request_number, :bigint)
      add(:pull_request_url, :string)
      add(:message_id, references(:messages, type: :binary_id, on_delete: :nothing))
      add(:last_error_code, :string)
      add(:release_action, :string)
      add(:completed_at, :utc_datetime_usec)
      add(:released_at, :utc_datetime_usec)
      add(:canceled_at, :utc_datetime_usec)

      timestamps(type: :utc_datetime_usec)
    end

    create(unique_index(:manual_reservations, [:job_id, :attempt_number]))
    create(index(:manual_reservations, [:repository_id, :status]))
    create(index(:manual_reservations, [:message_id]))
    create(index(:manual_reservations, [:status, :expires_at]))

    create(
      unique_index(:manual_reservations, [:job_id],
        where: "status IN ('active', 'reconciling', 'reconciliation_required', 'release_verifying', 'expired')",
        name: :manual_reservations_one_active_per_job
      )
    )

    create(constraint(:manual_reservations, :manual_reservations_attempt_number_check, check: "attempt_number > 0"))

    create(constraint(:manual_reservations, :manual_reservations_github_repository_id_check, check: "github_repository_id > 0"))

    create(
      constraint(:manual_reservations, :manual_reservations_status_check,
        check:
          "status IN ('active', 'reconciling', 'reconciliation_required', 'release_verifying', " <>
            "'expired', 'completed', 'released', 'canceled')"
      )
    )

    create(
      constraint(:manual_reservations, :manual_reservations_sha_check,
        check:
          "base_sha ~ '^[0-9a-f]{40}([0-9a-f]{24})?$' AND " <>
            "(submitted_commit_sha IS NULL OR submitted_commit_sha ~ '^[0-9a-f]{40}([0-9a-f]{24})?$')"
      )
    )

    create(
      constraint(:manual_reservations, :manual_reservations_digest_check,
        check:
          "job_input_digest ~ '^[0-9a-f]{64}$' AND " <>
            "(handoff_digest IS NULL OR handoff_digest ~ '^[0-9a-f]{64}$')"
      )
    )

    create(constraint(:manual_reservations, :manual_reservations_branch_check, check: "branch ~ '^codex/[A-Za-z0-9][A-Za-z0-9._/-]{0,199}$'"))

    create(
      constraint(:manual_reservations, :manual_reservations_completion_check,
        check:
          "status <> 'completed' OR " <>
            "(handoff_digest IS NOT NULL AND submitted_commit_sha IS NOT NULL AND " <>
            "pull_request_number IS NOT NULL AND pull_request_number > 0 AND " <>
            "pull_request_url IS NOT NULL AND message_id IS NOT NULL AND completed_at IS NOT NULL)"
      )
    )

    create(
      constraint(:manual_reservations, :manual_reservations_release_action_check,
        check:
          "(status = 'release_verifying' AND release_action IN ('release', 'cancel')) OR " <>
            "(status <> 'release_verifying' AND (release_action IS NULL OR status IN ('released', 'canceled')))"
      )
    )

    create(
      constraint(:manual_reservations, :manual_reservations_terminal_timestamp_check,
        check:
          "(status <> 'released' OR released_at IS NOT NULL) AND " <>
            "(status <> 'canceled' OR canceled_at IS NOT NULL)"
      )
    )
  end

  def down do
    drop(table(:manual_reservations))

    execute(
      "UPDATE jobs SET status = 'canceled', completed_at = NOW(), " <>
        "last_error = 'manual_reservation_schema_rollback' WHERE status = 'reserved'"
    )

    drop(constraint(:jobs, :jobs_status_check))

    create(constraint(:jobs, :jobs_status_check, check: "status IN ('queued', 'running', 'succeeded', 'failed', 'canceled')"))
  end
end
