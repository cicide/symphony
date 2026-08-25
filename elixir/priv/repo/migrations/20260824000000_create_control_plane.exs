defmodule SymphonyElixir.Repo.Migrations.CreateControlPlane do
  use Ecto.Migration

  def change do
    create table(:projects, primary_key: false) do
      add(:id, :binary_id, primary_key: true)
      add(:name, :string, null: false)
      add(:slug, :string, null: false)
      add(:settings, :map, null: false, default: %{})

      timestamps(type: :utc_datetime_usec)
    end

    create(unique_index(:projects, [:slug]))

    create table(:repositories, primary_key: false) do
      add(:id, :binary_id, primary_key: true)

      add(:project_id, references(:projects, type: :binary_id, on_delete: :delete_all), null: false)

      add(:provider, :string, null: false)
      add(:full_name, :string, null: false)
      add(:github_repository_id, :bigint, null: false)
      add(:clone_url, :string, null: false)
      add(:default_branch, :string, null: false, default: "main")
      add(:metadata, :map, null: false, default: %{})

      timestamps(type: :utc_datetime_usec)
    end

    create(index(:repositories, [:project_id]))
    create(unique_index(:repositories, [:provider, :full_name]))
    create(unique_index(:repositories, [:github_repository_id]))

    create table(:work_items, primary_key: false) do
      add(:id, :binary_id, primary_key: true)

      add(:project_id, references(:projects, type: :binary_id, on_delete: :delete_all), null: false)

      add(:tracker_kind, :string, null: false)
      add(:external_id, :string, null: false)
      add(:identifier, :string, null: false)
      add(:title, :text, null: false)
      add(:description, :text)
      add(:state, :string, null: false)
      add(:priority, :integer, null: false, default: 0)
      add(:url, :text)
      add(:branch_name, :string)
      add(:labels, {:array, :string}, null: false, default: [])
      add(:blocked_by, {:array, :string}, null: false, default: [])
      add(:tracker_snapshot, :map, null: false, default: %{})
      add(:orchestration_status, :string, null: false, default: "pending")
      add(:last_synced_at, :utc_datetime_usec)
      add(:lock_version, :integer, null: false, default: 1)

      timestamps(type: :utc_datetime_usec)
    end

    create(index(:work_items, [:project_id, :orchestration_status]))
    create(unique_index(:work_items, [:project_id, :tracker_kind, :external_id]))
    create(unique_index(:work_items, [:project_id, :tracker_kind, :identifier]))

    create(constraint(:work_items, :work_items_orchestration_status_check, check: "orchestration_status IN ('pending', 'active', 'blocked', 'completed', 'canceled')"))

    create table(:workers, primary_key: false) do
      add(:id, :binary_id, primary_key: true)
      add(:name, :string, null: false)
      add(:host, :string, null: false)
      add(:platform, :string, null: false)
      add(:status, :string, null: false, default: "offline")
      add(:capabilities, {:array, :string}, null: false, default: [])
      add(:max_concurrency, :integer, null: false, default: 1)
      add(:draining, :boolean, null: false, default: false)
      add(:last_heartbeat_at, :utc_datetime_usec)
      add(:credential_digest, :string, null: false)
      add(:fencing_generation, :bigint, null: false, default: 0)
      add(:metadata, :map, null: false, default: %{})

      timestamps(type: :utc_datetime_usec)
    end

    create(unique_index(:workers, [:name]))
    create(unique_index(:workers, [:credential_digest]))
    create(index(:workers, [:status, :draining]))

    create(constraint(:workers, :workers_status_check, check: "status IN ('online', 'offline', 'unhealthy')"))

    create(constraint(:workers, :workers_max_concurrency_check, check: "max_concurrency > 0"))

    create(constraint(:workers, :workers_fencing_generation_check, check: "fencing_generation >= 0"))

    create table(:jobs, primary_key: false) do
      add(:id, :binary_id, primary_key: true)

      add(:work_item_id, references(:work_items, type: :binary_id, on_delete: :delete_all), null: false)

      add(:repository_id, references(:repositories, type: :binary_id, on_delete: :restrict), null: false)

      add(:kind, :string, null: false)
      add(:status, :string, null: false, default: "queued")
      add(:priority, :integer, null: false, default: 0)
      add(:payload, :map, null: false, default: %{})
      add(:required_capabilities, {:array, :string}, null: false, default: [])
      add(:approval_action, :string)
      add(:approval_input_digest, :string, null: false)
      add(:assigned_worker_id, references(:workers, type: :binary_id, on_delete: :nilify_all))
      add(:available_at, :utc_datetime_usec, null: false)
      add(:lease_owner, :string)
      add(:lease_expires_at, :utc_datetime_usec)
      add(:lease_token_digest, :string)
      add(:lease_fencing_token, :bigint, null: false, default: 0)
      add(:claimed_at, :utc_datetime_usec)
      add(:completed_at, :utc_datetime_usec)
      add(:attempt_count, :integer, null: false, default: 0)
      add(:max_attempts, :integer, null: false, default: 3)
      add(:last_error, :text)

      timestamps(type: :utc_datetime_usec)
    end

    create(index(:jobs, [:work_item_id]))
    create(index(:jobs, [:repository_id]))
    create(index(:jobs, [:assigned_worker_id]))
    create(index(:jobs, [:status, :available_at, :priority]))
    create(index(:jobs, [:lease_expires_at], where: "status = 'running'"))

    create(constraint(:jobs, :jobs_kind_check, check: "kind IN ('agent', 'sync', 'merge', 'deploy', 'destructive', 'secret_change', 'notification')"))

    create(constraint(:jobs, :jobs_status_check, check: "status IN ('queued', 'running', 'succeeded', 'failed', 'canceled')"))

    create(constraint(:jobs, :jobs_approval_action_check, check: "approval_action IS NULL OR approval_action IN ('merge', 'deploy', 'destructive', 'secret_change')"))

    create(constraint(:jobs, :jobs_attempt_count_check, check: "attempt_count >= 0"))
    create(constraint(:jobs, :jobs_max_attempts_check, check: "max_attempts > 0"))
    create(constraint(:jobs, :jobs_lease_fencing_token_check, check: "lease_fencing_token >= 0"))

    create(
      constraint(:jobs, :jobs_lease_pair_check,
        check:
          "(lease_owner IS NULL AND lease_expires_at IS NULL AND lease_token_digest IS NULL) OR " <>
            "(lease_owner IS NOT NULL AND lease_expires_at IS NOT NULL AND lease_token_digest IS NOT NULL)"
      )
    )

    create table(:job_dependencies, primary_key: false) do
      add(:id, :binary_id, primary_key: true)
      add(:job_id, references(:jobs, type: :binary_id, on_delete: :delete_all), null: false)

      add(:depends_on_job_id, references(:jobs, type: :binary_id, on_delete: :delete_all), null: false)

      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    create(unique_index(:job_dependencies, [:job_id, :depends_on_job_id]))
    create(index(:job_dependencies, [:depends_on_job_id]))

    create(constraint(:job_dependencies, :job_dependencies_no_self_reference_check, check: "job_id <> depends_on_job_id"))

    create table(:runs, primary_key: false) do
      add(:id, :binary_id, primary_key: true)
      add(:job_id, references(:jobs, type: :binary_id, on_delete: :delete_all), null: false)
      add(:worker_id, references(:workers, type: :binary_id, on_delete: :restrict), null: false)
      add(:attempt_number, :integer, null: false)
      add(:status, :string, null: false, default: "running")
      add(:workspace_path, :string)
      add(:codex_thread_id, :string)
      add(:codex_session_id, :string)
      add(:started_at, :utc_datetime_usec, null: false)
      add(:heartbeat_at, :utc_datetime_usec, null: false)
      add(:finished_at, :utc_datetime_usec)
      add(:error, :text)
      add(:input_tokens, :bigint, null: false, default: 0)
      add(:output_tokens, :bigint, null: false, default: 0)
      add(:metadata, :map, null: false, default: %{})

      timestamps(type: :utc_datetime_usec)
    end

    create(unique_index(:runs, [:job_id, :attempt_number]))
    create(index(:runs, [:worker_id, :status]))
    create(index(:runs, [:job_id, :status]))

    create(constraint(:runs, :runs_status_check, check: "status IN ('running', 'succeeded', 'failed', 'canceled', 'timed_out')"))

    create(constraint(:runs, :runs_attempt_number_check, check: "attempt_number > 0"))
    create(constraint(:runs, :runs_input_tokens_check, check: "input_tokens >= 0"))
    create(constraint(:runs, :runs_output_tokens_check, check: "output_tokens >= 0"))

    create table(:run_events, primary_key: false) do
      add(:id, :binary_id, primary_key: true)
      add(:run_id, references(:runs, type: :binary_id, on_delete: :delete_all), null: false)
      add(:job_id, references(:jobs, type: :binary_id, on_delete: :delete_all), null: false)
      add(:worker_id, references(:workers, type: :binary_id, on_delete: :restrict), null: false)
      add(:sequence, :bigint, null: false)
      add(:source, :string, null: false)
      add(:source_sequence, :bigint, null: false)
      add(:kind, :string, null: false)
      add(:payload, :map, null: false, default: %{})
      add(:occurred_at, :utc_datetime_usec, null: false)

      timestamps(type: :utc_datetime_usec)
    end

    create(unique_index(:run_events, [:run_id, :sequence]))

    create(unique_index(:run_events, [:run_id, :source, :source_sequence], name: :run_events_source_idempotency_index))

    create(index(:run_events, [:job_id, :occurred_at]))
    create(index(:run_events, [:worker_id, :occurred_at]))
    create(constraint(:run_events, :run_events_sequence_check, check: "sequence > 0"))

    create(constraint(:run_events, :run_events_source_sequence_check, check: "source_sequence > 0"))

    create table(:messages, primary_key: false) do
      add(:id, :binary_id, primary_key: true)
      add(:job_id, references(:jobs, type: :binary_id, on_delete: :delete_all), null: false)
      add(:run_id, references(:runs, type: :binary_id, on_delete: :nilify_all))
      add(:sender, :string, null: false)
      add(:recipient, :string, null: false)
      add(:kind, :string, null: false, default: "coordination")
      add(:body, :text, null: false)
      add(:payload, :map, null: false, default: %{})
      add(:delivered_at, :utc_datetime_usec)
      add(:read_at, :utc_datetime_usec)

      timestamps(type: :utc_datetime_usec)
    end

    create(index(:messages, [:job_id, :inserted_at]))
    create(index(:messages, [:run_id]))
    create(index(:messages, [:recipient, :delivered_at]))

    create(constraint(:messages, :messages_kind_check, check: "kind IN ('coordination', 'status', 'question', 'answer', 'system')"))

    create table(:approval_requests, primary_key: false) do
      add(:id, :binary_id, primary_key: true)
      add(:job_id, references(:jobs, type: :binary_id, on_delete: :delete_all), null: false)
      add(:run_id, references(:runs, type: :binary_id, on_delete: :nilify_all))
      add(:action, :string, null: false)
      add(:input_digest, :string, null: false)
      add(:status, :string, null: false, default: "pending")
      add(:requested_by, :string, null: false)
      add(:decided_by, :string)
      add(:reason, :text)
      add(:context, :map, null: false, default: %{})
      add(:expires_at, :utc_datetime_usec)
      add(:decided_at, :utc_datetime_usec)
      add(:consumed_at, :utc_datetime_usec)

      timestamps(type: :utc_datetime_usec)
    end

    create(index(:approval_requests, [:job_id, :action, :status]))

    create(
      unique_index(:approval_requests, [:job_id, :action],
        where: "status = 'pending'",
        name: :approval_requests_one_pending_per_action
      )
    )

    create(constraint(:approval_requests, :approval_requests_action_check, check: "action IN ('merge', 'deploy', 'destructive', 'secret_change')"))

    create(constraint(:approval_requests, :approval_requests_status_check, check: "status IN ('pending', 'approved', 'rejected', 'expired', 'canceled', 'consumed')"))

    create table(:audit_events, primary_key: false) do
      add(:id, :binary_id, primary_key: true)
      add(:actor, :string, null: false)
      add(:action, :string, null: false)
      add(:target_type, :string, null: false)
      add(:target_id, :binary_id)
      add(:metadata, :map, null: false, default: %{})
      add(:occurred_at, :utc_datetime_usec, null: false)

      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    create(index(:audit_events, [:target_type, :target_id, :occurred_at]))
    create(index(:audit_events, [:actor, :occurred_at]))

    create table(:outbox_events, primary_key: false) do
      add(:id, :binary_id, primary_key: true)
      add(:aggregate_type, :string, null: false)
      add(:aggregate_id, :binary_id, null: false)
      add(:topic, :string, null: false)
      add(:event_type, :string, null: false)
      add(:idempotency_key, :string, null: false)
      add(:payload, :map, null: false, default: %{})
      add(:status, :string, null: false, default: "pending")
      add(:available_at, :utc_datetime_usec, null: false)
      add(:locked_by, :string)
      add(:locked_at, :utc_datetime_usec)
      add(:attempt_count, :integer, null: false, default: 0)
      add(:last_error, :text)
      add(:delivered_at, :utc_datetime_usec)

      timestamps(type: :utc_datetime_usec)
    end

    create(index(:outbox_events, [:status, :available_at]))
    create(index(:outbox_events, [:aggregate_type, :aggregate_id]))
    create(unique_index(:outbox_events, [:idempotency_key]))

    create(constraint(:outbox_events, :outbox_events_status_check, check: "status IN ('pending', 'processing', 'delivered', 'failed')"))

    create(constraint(:outbox_events, :outbox_events_attempt_count_check, check: "attempt_count >= 0"))
  end
end
