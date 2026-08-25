defmodule SymphonyElixir.ControlPlane.Run do
  @moduledoc """
  A durable execution attempt made by a worker for a job.
  """

  use Ecto.Schema
  import Ecto.Changeset

  alias SymphonyElixir.ControlPlane.Job
  alias SymphonyElixir.ControlPlane.SecretGuard
  alias SymphonyElixir.ControlPlane.Worker

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  @timestamps_opts [type: :utc_datetime_usec]

  schema "runs" do
    field(:attempt_number, :integer)
    field(:status, Ecto.Enum, values: [:running, :succeeded, :failed, :canceled, :timed_out], default: :running)
    field(:workspace_path, :string)
    field(:codex_thread_id, :string)
    field(:codex_session_id, :string)
    field(:started_at, :utc_datetime_usec)
    field(:heartbeat_at, :utc_datetime_usec)
    field(:finished_at, :utc_datetime_usec)
    field(:error, :string)
    field(:input_tokens, :integer, default: 0)
    field(:output_tokens, :integer, default: 0)
    field(:metadata, :map, default: %{})
    field(:coordination_context_manifest, :map, default: %{})

    belongs_to(:job, Job)
    belongs_to(:worker, Worker)
    has_many(:events, SymphonyElixir.ControlPlane.RunEvent)

    timestamps()
  end

  @type t :: %__MODULE__{}

  @spec changeset(t(), map()) :: Ecto.Changeset.t()
  def changeset(run, attrs) do
    run
    |> cast(attrs, [
      :job_id,
      :worker_id,
      :attempt_number,
      :status,
      :workspace_path,
      :codex_thread_id,
      :codex_session_id,
      :started_at,
      :heartbeat_at,
      :finished_at,
      :error,
      :input_tokens,
      :output_tokens,
      :metadata,
      :coordination_context_manifest
    ])
    |> validate_required([
      :job_id,
      :worker_id,
      :attempt_number,
      :status,
      :started_at,
      :heartbeat_at,
      :input_tokens,
      :output_tokens,
      :metadata
    ])
    |> validate_number(:attempt_number, greater_than: 0)
    |> validate_number(:input_tokens, greater_than_or_equal_to: 0)
    |> validate_number(:output_tokens, greater_than_or_equal_to: 0)
    |> SecretGuard.validate_json(:metadata)
    |> SecretGuard.validate_json(:coordination_context_manifest)
    |> foreign_key_constraint(:job_id)
    |> foreign_key_constraint(:worker_id)
    |> unique_constraint([:job_id, :attempt_number])
    |> check_constraint(:coordination_context_manifest,
      name: :runs_coordination_context_manifest_check
    )
  end
end
