defmodule SymphonyElixir.ControlPlane.Job do
  @moduledoc """
  A schedulable unit of work with durable attempts and a renewable lease.
  """

  use Ecto.Schema
  import Ecto.Changeset

  alias SymphonyElixir.ControlPlane.ApprovalPolicy
  alias SymphonyElixir.ControlPlane.Capability
  alias SymphonyElixir.ControlPlane.Digest
  alias SymphonyElixir.ControlPlane.Project
  alias SymphonyElixir.ControlPlane.Repository
  alias SymphonyElixir.ControlPlane.SecretGuard
  alias SymphonyElixir.ControlPlane.Worker
  alias SymphonyElixir.ControlPlane.WorkItem

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  @timestamps_opts [type: :utc_datetime_usec]

  @kinds [:agent, :sync, :merge, :deploy, :destructive, :secret_change, :notification]
  @statuses [
    :queued,
    :reserved,
    :running,
    :reconciliation_required,
    :succeeded,
    :failed,
    :canceled
  ]

  schema "jobs" do
    field(:kind, Ecto.Enum, values: @kinds)
    field(:status, Ecto.Enum, values: @statuses, default: :queued)
    field(:priority, :integer, default: 0)
    field(:payload, :map, default: %{})
    field(:required_capabilities, {:array, :string}, default: [])
    field(:approval_action, Ecto.Enum, values: ApprovalPolicy.actions())
    field(:approval_input_digest, :string)
    field(:available_at, :utc_datetime_usec)
    field(:lease_owner, :string)
    field(:lease_expires_at, :utc_datetime_usec)
    field(:lease_token_digest, :string, redact: true)
    field(:lease_fencing_token, :integer, default: 0)
    field(:lease_system_fencing_epoch, :integer, default: 0)
    field(:claimed_at, :utc_datetime_usec)
    field(:completed_at, :utc_datetime_usec)
    field(:attempt_count, :integer, default: 0)
    field(:max_attempts, :integer, default: 3)
    field(:last_error, :string)

    belongs_to(:project, Project)
    belongs_to(:work_item, WorkItem)
    belongs_to(:repository, Repository)
    belongs_to(:assigned_worker, Worker)

    has_many(:dependencies, SymphonyElixir.ControlPlane.JobDependency)
    has_many(:runs, SymphonyElixir.ControlPlane.Run)
    has_many(:messages, SymphonyElixir.ControlPlane.Message)
    has_many(:approval_requests, SymphonyElixir.ControlPlane.ApprovalRequest)
    has_many(:manual_reservations, SymphonyElixir.ControlPlane.ManualReservation)
    has_one(:pull_request_projection, SymphonyElixir.ControlPlane.PullRequestProjection)

    timestamps()
  end

  @type kind :: :agent | :sync | :merge | :deploy | :destructive | :secret_change | :notification
  @type status ::
          :queued
          | :reserved
          | :running
          | :reconciliation_required
          | :succeeded
          | :failed
          | :canceled
  @type t :: %__MODULE__{}

  @spec approval_input(t()) :: map()
  def approval_input(%__MODULE__{} = job) do
    %{
      work_item_id: job.work_item_id,
      repository_id: job.repository_id,
      kind: job.kind,
      approval_action: job.approval_action,
      assigned_worker_id: job.assigned_worker_id,
      required_capabilities: job.required_capabilities || [],
      payload: job.payload || %{}
    }
  end

  @spec approval_input_digest(t()) :: String.t()
  def approval_input_digest(%__MODULE__{} = job), do: job |> approval_input() |> Digest.sha256()

  @spec changeset(t(), map()) :: Ecto.Changeset.t()
  def changeset(job, attrs) do
    job
    |> cast(attrs, [
      :work_item_id,
      :repository_id,
      :project_id,
      :kind,
      :status,
      :priority,
      :payload,
      :required_capabilities,
      :approval_action,
      :approval_input_digest,
      :assigned_worker_id,
      :available_at,
      :lease_owner,
      :lease_expires_at,
      :lease_token_digest,
      :lease_fencing_token,
      :lease_system_fencing_epoch,
      :claimed_at,
      :completed_at,
      :attempt_count,
      :max_attempts,
      :last_error
    ])
    |> normalize_capabilities()
    |> put_default_available_at()
    |> enforce_approval_action()
    |> validate_protected_executor()
    |> put_approval_input_digest()
    |> validate_required([
      :work_item_id,
      :repository_id,
      :project_id,
      :kind,
      :status,
      :priority,
      :payload,
      :required_capabilities,
      :approval_input_digest,
      :available_at,
      :attempt_count,
      :max_attempts,
      :lease_fencing_token
    ])
    |> validate_number(:attempt_count, greater_than_or_equal_to: 0)
    |> validate_number(:max_attempts, greater_than: 0)
    |> validate_number(:lease_fencing_token, greater_than_or_equal_to: 0)
    |> validate_number(:lease_system_fencing_epoch, greater_than_or_equal_to: 0)
    |> validate_format(:approval_input_digest, ~r/^[a-f0-9]{64}$/)
    |> validate_format(:lease_token_digest, ~r/^[a-f0-9]{64}$/)
    |> SecretGuard.validate_json(:payload)
    |> foreign_key_constraint(:work_item_id)
    |> foreign_key_constraint(:repository_id)
    |> foreign_key_constraint(:project_id)
    |> foreign_key_constraint(:assigned_worker_id)
    |> foreign_key_constraint(:work_item_id, name: :jobs_work_item_project_fkey)
    |> foreign_key_constraint(:repository_id, name: :jobs_repository_project_fkey)
    |> check_constraint(:approval_action, name: :jobs_approval_action_check)
    |> check_constraint(:lease_owner, name: :jobs_lease_pair_check)
    |> check_constraint(:lease_system_fencing_epoch,
      name: :jobs_lease_system_fencing_epoch_check
    )
  end

  defp normalize_capabilities(changeset) do
    case fetch_change(changeset, :required_capabilities) do
      {:ok, capabilities} ->
        case Capability.normalize_list(capabilities, 100) do
          {:ok, normalized} ->
            put_change(changeset, :required_capabilities, normalized)

          {:error, :invalid_capabilities} ->
            add_error(changeset, :required_capabilities, "must contain valid capability names")
        end

      :error ->
        changeset
    end
  end

  defp put_default_available_at(changeset) do
    case get_field(changeset, :available_at) do
      nil -> put_change(changeset, :available_at, DateTime.utc_now())
      _available_at -> changeset
    end
  end

  defp enforce_approval_action(changeset) do
    expected_action = ApprovalPolicy.required_action(get_field(changeset, :kind))
    actual_action = get_field(changeset, :approval_action)

    case {expected_action, actual_action} do
      {nil, nil} -> changeset
      {nil, _action} -> add_error(changeset, :approval_action, "must be empty for this job kind")
      {expected_action, nil} -> put_change(changeset, :approval_action, expected_action)
      {action, action} -> changeset
      {expected_action, _other_action} -> add_error(changeset, :approval_action, "must be #{expected_action} for this job kind")
    end
  end

  defp put_approval_input_digest(changeset) do
    digest = changeset |> apply_changes() |> approval_input_digest()
    put_change(changeset, :approval_input_digest, digest)
  end

  defp validate_protected_executor(changeset) do
    if get_field(changeset, :approval_action) && is_nil(get_field(changeset, :assigned_worker_id)) do
      add_error(changeset, :assigned_worker_id, "must be pinned before a protected job is enqueued")
    else
      changeset
    end
  end
end
