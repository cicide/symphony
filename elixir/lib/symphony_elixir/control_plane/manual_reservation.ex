defmodule SymphonyElixir.ControlPlane.ManualReservation do
  @moduledoc """
  Immutable-attempt history and fail-closed state for one manual Codex App job.

  Repository identity, the trusted base commit, the assigned branch, and the
  deterministic pull-request text are copied from the queued job at reservation
  time. Later handoff operations never accept those values from an operator.
  """

  use Ecto.Schema
  import Ecto.Changeset

  alias SymphonyElixir.ControlPlane.Job
  alias SymphonyElixir.ControlPlane.Message
  alias SymphonyElixir.ControlPlane.Repository
  alias SymphonyElixir.ControlPlane.SecretGuard

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  @timestamps_opts [type: :utc_datetime_usec]

  @statuses [
    :active,
    :reconciling,
    :reconciliation_required,
    :release_verifying,
    :expired,
    :completed,
    :released,
    :canceled
  ]

  schema "manual_reservations" do
    field(:attempt_number, :integer)
    field(:operator, :string)
    field(:status, Ecto.Enum, values: @statuses, default: :active)
    field(:job_input_digest, :string)
    field(:repository_full_name, :string)
    field(:github_repository_id, :integer)
    field(:base_branch, :string)
    field(:base_sha, :string)
    field(:branch, :string)
    field(:pull_request_title, :string)
    field(:pull_request_body, :string)
    field(:expires_at, :utc_datetime_usec)
    field(:handoff, :map, default: %{})
    field(:handoff_digest, :string)
    field(:submitted_commit_sha, :string)
    field(:pull_request_number, :integer)
    field(:pull_request_url, :string)
    field(:last_error_code, :string)
    field(:release_action, Ecto.Enum, values: [:release, :cancel])
    field(:completed_at, :utc_datetime_usec)
    field(:released_at, :utc_datetime_usec)
    field(:canceled_at, :utc_datetime_usec)
    field(:coordination_context_manifest, :map, default: %{})

    belongs_to(:job, Job)
    belongs_to(:repository, Repository)
    belongs_to(:message, Message)

    timestamps()
  end

  @type status ::
          :active
          | :reconciling
          | :reconciliation_required
          | :release_verifying
          | :expired
          | :completed
          | :released
          | :canceled

  @type t :: %__MODULE__{}

  @spec changeset(t(), map()) :: Ecto.Changeset.t()
  def changeset(reservation, attrs) do
    reservation
    |> cast(attrs, [
      :job_id,
      :repository_id,
      :attempt_number,
      :operator,
      :status,
      :job_input_digest,
      :repository_full_name,
      :github_repository_id,
      :base_branch,
      :base_sha,
      :branch,
      :pull_request_title,
      :pull_request_body,
      :expires_at,
      :handoff,
      :handoff_digest,
      :submitted_commit_sha,
      :pull_request_number,
      :pull_request_url,
      :message_id,
      :last_error_code,
      :release_action,
      :completed_at,
      :released_at,
      :canceled_at,
      :coordination_context_manifest
    ])
    |> validate_required([
      :job_id,
      :repository_id,
      :attempt_number,
      :operator,
      :status,
      :job_input_digest,
      :repository_full_name,
      :github_repository_id,
      :base_branch,
      :base_sha,
      :branch,
      :pull_request_title,
      :pull_request_body,
      :expires_at,
      :handoff
    ])
    |> validate_number(:attempt_number, greater_than: 0)
    |> validate_number(:github_repository_id, greater_than: 0)
    |> validate_number(:pull_request_number, greater_than: 0)
    |> validate_length(:operator, min: 1, max: 128)
    |> validate_format(:operator, ~r/\A[A-Za-z0-9][A-Za-z0-9@._:+\/-]{0,127}\z/)
    |> validate_length(:repository_full_name, min: 3, max: 255)
    |> validate_format(:repository_full_name, ~r/\A[^\s\/]+\/[^\s\/]+\z/)
    |> validate_length(:base_branch, min: 1, max: 200)
    |> validate_format(:base_branch, ~r/\A[A-Za-z0-9][A-Za-z0-9._\/-]{0,199}\z/)
    |> validate_length(:branch, min: 7, max: 206)
    |> validate_format(:branch, ~r/\Acodex\/[A-Za-z0-9][A-Za-z0-9._\/-]{0,199}\z/)
    |> validate_length(:pull_request_title, min: 1, max: 256)
    |> validate_length(:pull_request_body, min: 1, max: 8_000)
    |> validate_length(:last_error_code, max: 100)
    |> validate_length(:pull_request_url, max: 500)
    |> validate_format(:job_input_digest, ~r/\A[a-f0-9]{64}\z/)
    |> validate_format(:handoff_digest, ~r/\A[a-f0-9]{64}\z/)
    |> validate_format(:base_sha, ~r/\A(?:[a-f0-9]{40}|[a-f0-9]{64})\z/)
    |> validate_format(:submitted_commit_sha, ~r/\A(?:[a-f0-9]{40}|[a-f0-9]{64})\z/)
    |> validate_format(
      :pull_request_url,
      ~r{\Ahttps://github\.com/[^/\s]+/[^/\s]+/pull/[1-9][0-9]*\z}
    )
    |> SecretGuard.validate_json(:handoff)
    |> SecretGuard.validate_json(:coordination_context_manifest)
    |> foreign_key_constraint(:job_id)
    |> foreign_key_constraint(:repository_id)
    |> foreign_key_constraint(:message_id)
    |> unique_constraint([:job_id, :attempt_number])
    |> check_constraint(:coordination_context_manifest,
      name: :manual_reservations_coordination_context_manifest_check
    )
    |> unique_constraint(:job_id, name: :manual_reservations_one_active_per_job)
    |> check_constraint(:attempt_number, name: :manual_reservations_attempt_number_check)
    |> check_constraint(:github_repository_id,
      name: :manual_reservations_github_repository_id_check
    )
    |> check_constraint(:status, name: :manual_reservations_status_check)
    |> check_constraint(:base_sha, name: :manual_reservations_sha_check)
    |> check_constraint(:job_input_digest, name: :manual_reservations_digest_check)
    |> check_constraint(:branch, name: :manual_reservations_branch_check)
    |> check_constraint(:status, name: :manual_reservations_completion_check)
    |> check_constraint(:release_action, name: :manual_reservations_release_action_check)
    |> check_constraint(:status, name: :manual_reservations_terminal_timestamp_check)
  end
end
