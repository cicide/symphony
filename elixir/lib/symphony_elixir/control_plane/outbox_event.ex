defmodule SymphonyElixir.ControlPlane.OutboxEvent do
  @moduledoc """
  A transactionally persisted integration event awaiting delivery.
  """

  use Ecto.Schema
  import Ecto.Changeset

  alias SymphonyElixir.ControlPlane.SecretGuard

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  @timestamps_opts [type: :utc_datetime_usec]

  schema "outbox_events" do
    field(:aggregate_type, :string)
    field(:aggregate_id, :binary_id)
    field(:topic, :string)
    field(:event_type, :string)
    field(:idempotency_key, :string)
    field(:payload, :map, default: %{})
    field(:status, Ecto.Enum, values: [:pending, :processing, :delivered, :failed], default: :pending)
    field(:available_at, :utc_datetime_usec)
    field(:locked_by, :string)
    field(:locked_at, :utc_datetime_usec)
    field(:lock_expires_at, :utc_datetime_usec)
    field(:dispatch_deadline_at, :utc_datetime_usec)
    field(:lock_system_fencing_epoch, :integer)
    field(:attempt_count, :integer, default: 0)
    field(:last_error, :string)
    field(:delivered_at, :utc_datetime_usec)

    timestamps()
  end

  @type t :: %__MODULE__{}

  @spec changeset(t(), map()) :: Ecto.Changeset.t()
  def changeset(outbox_event, attrs) do
    outbox_event
    |> cast(attrs, [
      :aggregate_type,
      :aggregate_id,
      :topic,
      :event_type,
      :idempotency_key,
      :payload,
      :status,
      :available_at,
      :locked_by,
      :locked_at,
      :lock_expires_at,
      :dispatch_deadline_at,
      :lock_system_fencing_epoch,
      :attempt_count,
      :last_error,
      :delivered_at
    ])
    |> put_default_available_at()
    |> validate_required([
      :aggregate_type,
      :aggregate_id,
      :topic,
      :event_type,
      :idempotency_key,
      :payload,
      :status,
      :available_at,
      :attempt_count
    ])
    |> validate_number(:attempt_count, greater_than_or_equal_to: 0)
    |> validate_number(:lock_system_fencing_epoch, greater_than: 0)
    |> SecretGuard.validate_json(:payload)
    |> unique_constraint(:idempotency_key)
    |> check_constraint(:lock_system_fencing_epoch,
      name: :outbox_events_system_fencing_epoch_check
    )
  end

  defp put_default_available_at(changeset) do
    case get_field(changeset, :available_at) do
      nil -> put_change(changeset, :available_at, DateTime.utc_now())
      _available_at -> changeset
    end
  end
end
