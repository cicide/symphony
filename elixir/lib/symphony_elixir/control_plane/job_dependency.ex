defmodule SymphonyElixir.ControlPlane.JobDependency do
  @moduledoc """
  A directed prerequisite edge between two jobs.
  """

  use Ecto.Schema
  import Ecto.Changeset

  alias SymphonyElixir.ControlPlane.Job

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  @timestamps_opts [type: :utc_datetime_usec, updated_at: false]

  schema "job_dependencies" do
    belongs_to(:job, Job)
    belongs_to(:depends_on_job, Job)

    timestamps()
  end

  @type t :: %__MODULE__{}

  @spec changeset(t(), map()) :: Ecto.Changeset.t()
  def changeset(dependency, attrs) do
    dependency
    |> cast(attrs, [:job_id, :depends_on_job_id])
    |> validate_required([:job_id, :depends_on_job_id])
    |> validate_not_self_referential()
    |> foreign_key_constraint(:job_id)
    |> foreign_key_constraint(:depends_on_job_id)
    |> unique_constraint([:job_id, :depends_on_job_id])
    |> check_constraint(:depends_on_job_id, name: :job_dependencies_no_self_reference_check)
  end

  defp validate_not_self_referential(changeset) do
    if get_field(changeset, :job_id) == get_field(changeset, :depends_on_job_id) do
      add_error(changeset, :depends_on_job_id, "cannot reference the same job")
    else
      changeset
    end
  end
end
