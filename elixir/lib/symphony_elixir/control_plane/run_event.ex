defmodule SymphonyElixir.ControlPlane.RunEvent do
  @moduledoc """
  An ordered, durable event emitted during a run.
  """

  use Ecto.Schema
  import Ecto.Changeset

  alias SymphonyElixir.ControlPlane.Job
  alias SymphonyElixir.ControlPlane.Run
  alias SymphonyElixir.ControlPlane.SecretGuard
  alias SymphonyElixir.ControlPlane.Worker

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  @timestamps_opts [type: :utc_datetime_usec]

  schema "run_events" do
    field(:sequence, :integer)
    field(:source, :string)
    field(:source_sequence, :integer)
    field(:kind, :string)
    field(:payload, :map, default: %{})
    field(:occurred_at, :utc_datetime_usec)

    belongs_to(:run, Run)
    belongs_to(:job, Job)
    belongs_to(:worker, Worker)

    timestamps()
  end

  @type t :: %__MODULE__{}

  @spec changeset(t(), map()) :: Ecto.Changeset.t()
  def changeset(run_event, attrs) do
    run_event
    |> cast(attrs, [
      :run_id,
      :job_id,
      :worker_id,
      :sequence,
      :source,
      :source_sequence,
      :kind,
      :payload,
      :occurred_at
    ])
    |> validate_required([
      :run_id,
      :job_id,
      :worker_id,
      :sequence,
      :source,
      :source_sequence,
      :kind,
      :payload,
      :occurred_at
    ])
    |> validate_number(:sequence, greater_than: 0)
    |> validate_number(:source_sequence, greater_than: 0)
    |> SecretGuard.validate_json(:payload)
    |> foreign_key_constraint(:run_id)
    |> foreign_key_constraint(:job_id)
    |> foreign_key_constraint(:worker_id)
    |> unique_constraint([:run_id, :sequence])
    |> unique_constraint([:run_id, :source, :source_sequence], name: :run_events_source_idempotency_index)
  end
end
