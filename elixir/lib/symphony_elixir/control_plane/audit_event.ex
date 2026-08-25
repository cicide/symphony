defmodule SymphonyElixir.ControlPlane.AuditEvent do
  @moduledoc """
  Append-only audit evidence for control-plane mutations and decisions.
  """

  use Ecto.Schema
  import Ecto.Changeset

  alias SymphonyElixir.ControlPlane.SecretGuard

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  @timestamps_opts [type: :utc_datetime_usec, updated_at: false]

  schema "audit_events" do
    field(:actor, :string)
    field(:action, :string)
    field(:target_type, :string)
    field(:target_id, :binary_id)
    field(:metadata, :map, default: %{})
    field(:occurred_at, :utc_datetime_usec)

    timestamps()
  end

  @type t :: %__MODULE__{}

  @spec changeset(t(), map()) :: Ecto.Changeset.t()
  def changeset(audit_event, attrs) do
    audit_event
    |> cast(attrs, [:actor, :action, :target_type, :target_id, :metadata, :occurred_at])
    |> put_default_occurred_at()
    |> validate_required([:actor, :action, :target_type, :metadata, :occurred_at])
    |> SecretGuard.validate_text(:actor, maximum_bytes: 320, allow_blank: false)
    |> SecretGuard.validate_json(:metadata)
  end

  defp put_default_occurred_at(changeset) do
    case get_field(changeset, :occurred_at) do
      nil -> put_change(changeset, :occurred_at, DateTime.utc_now())
      _occurred_at -> changeset
    end
  end
end
