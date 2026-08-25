defmodule SymphonyElixir.ControlPlane.PullRequestProjection do
  @moduledoc """
  A bounded, credential-free projection of one GitHub pull request owned by a
  completed agent job.
  """

  use Ecto.Schema
  import Ecto.Changeset

  alias SymphonyElixir.ControlPlane.Job
  alias SymphonyElixir.ControlPlane.Repository

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  @timestamps_opts [type: :utc_datetime_usec]

  @states [:open, :closed, :merged, :unknown]
  @check_states [:pending, :success, :failure, :unknown]
  @review_states [:none, :pending, :approved, :changes_requested, :unknown]

  schema "pull_request_projections" do
    field(:number, :integer)
    field(:url, :string)
    field(:head_branch, :string)
    field(:head_sha, :string)
    field(:base_branch, :string)
    field(:draft, :boolean)
    field(:state, Ecto.Enum, values: @states)
    field(:check_state, Ecto.Enum, values: @check_states, default: :unknown)
    field(:review_state, Ecto.Enum, values: @review_states, default: :unknown)
    field(:check_run_count, :integer, default: 0)
    field(:status_context_count, :integer, default: 0)
    field(:review_count, :integer, default: 0)
    field(:last_reconciled_at, :utc_datetime_usec)
    field(:last_reconcile_error, :string)
    field(:next_reconcile_at, :utc_datetime_usec)
    field(:reconcile_attempt_count, :integer, default: 0)

    belongs_to(:job, Job)
    belongs_to(:repository, Repository)

    timestamps()
  end

  @type state :: :open | :closed | :merged | :unknown
  @type check_state :: :pending | :success | :failure | :unknown

  @type review_state ::
          :none | :pending | :approved | :changes_requested | :unknown

  @type t :: %__MODULE__{}

  @spec changeset(t(), map()) :: Ecto.Changeset.t()
  def changeset(projection, attrs) do
    projection
    |> cast(attrs, [
      :job_id,
      :repository_id,
      :number,
      :url,
      :head_branch,
      :head_sha,
      :base_branch,
      :draft,
      :state,
      :check_state,
      :review_state,
      :check_run_count,
      :status_context_count,
      :review_count,
      :last_reconciled_at,
      :last_reconcile_error,
      :next_reconcile_at,
      :reconcile_attempt_count
    ])
    |> validate_required([
      :job_id,
      :repository_id,
      :number,
      :url,
      :head_branch,
      :head_sha,
      :base_branch,
      :draft,
      :state,
      :check_state,
      :review_state,
      :check_run_count,
      :status_context_count,
      :review_count,
      :next_reconcile_at,
      :reconcile_attempt_count
    ])
    |> validate_number(:number, greater_than: 0)
    |> validate_length(:url, max: 500)
    |> validate_format(:url, ~r{\Ahttps://github\.com/[^/\s]+/[^/\s]+/pull/[1-9][0-9]*\z})
    |> validate_length(:head_branch, min: 1, max: 240)
    |> validate_length(:base_branch, min: 1, max: 240)
    |> validate_format(:head_sha, ~r/\A(?:[a-f0-9]{40}|[a-f0-9]{64})\z/)
    |> validate_count(:check_run_count)
    |> validate_count(:status_context_count)
    |> validate_count(:review_count)
    |> validate_number(:reconcile_attempt_count, greater_than_or_equal_to: 0)
    |> validate_length(:last_reconcile_error, max: 100)
    |> foreign_key_constraint(:job_id)
    |> foreign_key_constraint(:repository_id)
    |> unique_constraint(:job_id)
    |> unique_constraint([:repository_id, :number])
    |> check_constraint(:number, name: :pull_request_projections_number_check)
    |> check_constraint(:state, name: :pull_request_projections_state_check)
    |> check_constraint(:check_state, name: :pull_request_projections_check_state_check)
    |> check_constraint(:review_state, name: :pull_request_projections_review_state_check)
    |> check_constraint(:check_run_count, name: :pull_request_projections_counts_check)
  end

  defp validate_count(changeset, field) do
    validate_number(changeset, field,
      greater_than_or_equal_to: 0,
      less_than_or_equal_to: 100
    )
  end
end
