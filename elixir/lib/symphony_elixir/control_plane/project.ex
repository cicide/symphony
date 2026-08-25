defmodule SymphonyElixir.ControlPlane.Project do
  @moduledoc """
  A durable coordination boundary containing repositories and tracker work.
  """

  use Ecto.Schema
  import Ecto.Changeset

  alias SymphonyElixir.ControlPlane.SecretGuard

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  @timestamps_opts [type: :utc_datetime_usec]

  schema "projects" do
    field(:name, :string)
    field(:slug, :string)
    field(:settings, :map, default: %{})

    has_many(:repositories, SymphonyElixir.ControlPlane.Repository)
    has_many(:work_items, SymphonyElixir.ControlPlane.WorkItem)

    timestamps()
  end

  @type t :: %__MODULE__{}

  @spec changeset(t(), map()) :: Ecto.Changeset.t()
  def changeset(project, attrs) do
    project
    |> cast(attrs, [:name, :slug, :settings])
    |> validate_required([:name, :slug, :settings])
    |> validate_length(:name, min: 1, max: 255)
    |> validate_format(:slug, ~r/^[a-z0-9]+(?:-[a-z0-9]+)*$/)
    |> SecretGuard.validate_json(:settings)
    |> unique_constraint(:slug)
  end
end
