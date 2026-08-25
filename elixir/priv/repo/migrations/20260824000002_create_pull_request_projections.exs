defmodule SymphonyElixir.Repo.Migrations.CreatePullRequestProjections do
  use Ecto.Migration

  def change do
    create table(:pull_request_projections, primary_key: false) do
      add(:id, :binary_id, primary_key: true)
      add(:job_id, references(:jobs, type: :binary_id, on_delete: :delete_all), null: false)

      add(:repository_id, references(:repositories, type: :binary_id, on_delete: :restrict), null: false)

      add(:number, :bigint, null: false)
      add(:url, :string, null: false)
      add(:head_branch, :string, null: false)
      add(:head_sha, :string, null: false)
      add(:base_branch, :string, null: false)
      add(:draft, :boolean, null: false)
      add(:state, :string, null: false)
      add(:check_state, :string, null: false, default: "unknown")
      add(:review_state, :string, null: false, default: "unknown")
      add(:check_run_count, :integer, null: false, default: 0)
      add(:status_context_count, :integer, null: false, default: 0)
      add(:review_count, :integer, null: false, default: 0)
      add(:last_reconciled_at, :utc_datetime_usec)
      add(:last_reconcile_error, :string)
      add(:next_reconcile_at, :utc_datetime_usec, null: false)
      add(:reconcile_attempt_count, :integer, null: false, default: 0)

      timestamps(type: :utc_datetime_usec)
    end

    create(unique_index(:pull_request_projections, [:job_id]))
    create(unique_index(:pull_request_projections, [:repository_id, :number]))

    create(
      index(:pull_request_projections, [:next_reconcile_at],
        where: "state IN ('open', 'unknown')",
        name: :pull_request_projections_due_index
      )
    )

    create(constraint(:pull_request_projections, :pull_request_projections_number_check, check: "number > 0"))

    create(constraint(:pull_request_projections, :pull_request_projections_state_check, check: "state IN ('open', 'closed', 'merged', 'unknown')"))

    create(constraint(:pull_request_projections, :pull_request_projections_check_state_check, check: "check_state IN ('pending', 'success', 'failure', 'unknown')"))

    create(constraint(:pull_request_projections, :pull_request_projections_review_state_check, check: "review_state IN ('none', 'pending', 'approved', 'changes_requested', 'unknown')"))

    create(
      constraint(:pull_request_projections, :pull_request_projections_counts_check,
        check:
          "check_run_count >= 0 AND check_run_count <= 100 AND " <>
            "status_context_count >= 0 AND status_context_count <= 100 AND " <>
            "review_count >= 0 AND review_count <= 100 AND reconcile_attempt_count >= 0"
      )
    )
  end
end
