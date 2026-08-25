defmodule SymphonyElixir.ControlPlane.RepositoryCredentialRateLimit do
  @moduledoc """
  Durable fixed-window rate-limit state for repository credential requests.

  Each run has independent fetch and push buckets. The table stores counters
  and timing metadata only; installation tokens are never persisted.
  """

  use Ecto.Schema
  import Ecto.Changeset

  alias SymphonyElixir.ControlPlane.Run

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  @timestamps_opts [type: :utc_datetime_usec]

  schema "repository_credential_rate_limits" do
    field(:purpose, Ecto.Enum, values: [:fetch, :push])
    field(:window_started_at, :utc_datetime_usec)
    field(:request_count, :integer, default: 0)

    belongs_to(:run, Run)

    timestamps()
  end

  @type purpose :: :fetch | :push
  @type t :: %__MODULE__{}

  @spec changeset(t(), map()) :: Ecto.Changeset.t()
  def changeset(rate_limit, attrs) do
    rate_limit
    |> cast(attrs, [:run_id, :purpose, :window_started_at, :request_count])
    |> validate_required([:run_id, :purpose, :window_started_at, :request_count])
    |> validate_number(:request_count, greater_than_or_equal_to: 0)
    |> foreign_key_constraint(:run_id)
    |> unique_constraint([:run_id, :purpose])
    |> check_constraint(:purpose, name: :repository_credential_rate_limits_purpose_check)
    |> check_constraint(:request_count,
      name: :repository_credential_rate_limits_request_count_check
    )
  end
end
