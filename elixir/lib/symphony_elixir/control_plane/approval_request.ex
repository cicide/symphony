defmodule SymphonyElixir.ControlPlane.ApprovalRequest do
  @moduledoc """
  An explicit human decision gate for a protected job action.
  """

  use Ecto.Schema
  import Ecto.Changeset

  alias SymphonyElixir.ControlPlane.ApprovalPolicy
  alias SymphonyElixir.ControlPlane.Job
  alias SymphonyElixir.ControlPlane.Run
  alias SymphonyElixir.ControlPlane.SecretGuard

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  @timestamps_opts [type: :utc_datetime_usec]
  @statuses [:pending, :approved, :rejected, :expired, :canceled, :consumed]

  schema "approval_requests" do
    field(:action, Ecto.Enum, values: ApprovalPolicy.actions())
    field(:input_digest, :string)
    field(:status, Ecto.Enum, values: @statuses, default: :pending)
    field(:requested_by, :string)
    field(:decided_by, :string)
    field(:reason, :string)
    field(:context, :map, default: %{})
    field(:expires_at, :utc_datetime_usec)
    field(:decided_at, :utc_datetime_usec)
    field(:consumed_at, :utc_datetime_usec)

    belongs_to(:job, Job)
    belongs_to(:run, Run)

    timestamps()
  end

  @type status :: :pending | :approved | :rejected | :expired | :canceled | :consumed
  @type t :: %__MODULE__{}

  @spec changeset(t(), map()) :: Ecto.Changeset.t()
  def changeset(approval_request, attrs) do
    approval_request
    |> cast(attrs, [
      :job_id,
      :run_id,
      :action,
      :input_digest,
      :status,
      :requested_by,
      :decided_by,
      :reason,
      :context,
      :expires_at,
      :decided_at,
      :consumed_at
    ])
    |> validate_required([
      :job_id,
      :action,
      :input_digest,
      :status,
      :requested_by,
      :context,
      :expires_at
    ])
    |> validate_format(:input_digest, ~r/^[a-f0-9]{64}$/)
    |> SecretGuard.validate_text(:requested_by, maximum_bytes: 320, allow_blank: false)
    |> SecretGuard.validate_text(:decided_by, maximum_bytes: 320, allow_blank: false)
    |> SecretGuard.validate_text(:reason, maximum_bytes: 2_000)
    |> SecretGuard.validate_json(:context)
    |> foreign_key_constraint(:job_id)
    |> foreign_key_constraint(:run_id)
    |> unique_constraint([:job_id, :action], name: :approval_requests_one_pending_per_action)
  end

  @spec decision_changeset(t(), :approved | :rejected, map(), DateTime.t()) ::
          Ecto.Changeset.t()
  def decision_changeset(approval_request, decision, attrs, %DateTime{} = decided_at)
      when decision in [:approved, :rejected] do
    approval_request
    |> cast(attrs, [:decided_by, :reason])
    |> put_change(:status, decision)
    |> put_change(:decided_at, decided_at)
    |> validate_required([:decided_by, :decided_at])
    |> SecretGuard.validate_text(:decided_by, maximum_bytes: 320, allow_blank: false)
    |> SecretGuard.validate_text(:reason, maximum_bytes: 2_000)
  end
end
