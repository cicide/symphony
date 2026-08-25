defmodule SymphonyElixir.ControlPlane.Repository do
  @moduledoc """
  Git repository metadata without embedded credentials.
  """

  use Ecto.Schema
  import Ecto.Changeset

  alias SymphonyElixir.ControlPlane.Project
  alias SymphonyElixir.ControlPlane.SecretGuard

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  @timestamps_opts [type: :utc_datetime_usec]

  schema "repositories" do
    field(:provider, Ecto.Enum, values: [:github])
    field(:full_name, :string)
    field(:github_repository_id, :integer)
    field(:clone_url, :string)
    field(:default_branch, :string, default: "main")
    field(:metadata, :map, default: %{})

    belongs_to(:project, Project)
    has_many(:pull_request_projections, SymphonyElixir.ControlPlane.PullRequestProjection)
    has_many(:worker_scopes, SymphonyElixir.ControlPlane.WorkerRepositoryScope)

    timestamps()
  end

  @type t :: %__MODULE__{}

  @spec changeset(t(), map()) :: Ecto.Changeset.t()
  def changeset(repository, attrs) do
    repository
    |> cast(attrs, [
      :project_id,
      :provider,
      :full_name,
      :github_repository_id,
      :clone_url,
      :default_branch,
      :metadata
    ])
    |> validate_required([
      :project_id,
      :provider,
      :full_name,
      :github_repository_id,
      :clone_url,
      :default_branch,
      :metadata
    ])
    |> validate_format(:full_name, ~r/^[^\s\/]+\/[^\s\/]+$/)
    |> validate_number(:github_repository_id, greater_than: 0)
    |> SecretGuard.validate_credential_free_url(:clone_url)
    |> SecretGuard.validate_json(:metadata)
    |> foreign_key_constraint(:project_id)
    |> foreign_key_constraint(:project_id, name: :jobs_repository_project_fkey)
    |> unique_constraint([:provider, :full_name])
    |> unique_constraint(:github_repository_id)
  end
end
