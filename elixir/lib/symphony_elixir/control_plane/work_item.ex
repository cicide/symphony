defmodule SymphonyElixir.ControlPlane.WorkItem do
  @moduledoc """
  Durable snapshot of a task-tracker work item and its orchestration state.
  """

  use Ecto.Schema
  import Ecto.Changeset

  alias SymphonyElixir.ControlPlane.Project
  alias SymphonyElixir.ControlPlane.SecretGuard

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  @timestamps_opts [type: :utc_datetime_usec]
  @title_max_bytes 1_000
  @url_max_bytes 2_048

  schema "work_items" do
    field(:tracker_kind, Ecto.Enum, values: [:linear])
    field(:external_id, :string)
    field(:identifier, :string)
    field(:title, :string)
    field(:description, :string)
    field(:state, :string)
    field(:priority, :integer, default: 0)
    field(:url, :string)
    field(:branch_name, :string)
    field(:labels, {:array, :string}, default: [])
    field(:blocked_by, {:array, :string}, default: [])
    field(:tracker_snapshot, :map, default: %{})

    field(:orchestration_status, Ecto.Enum,
      values: [:pending, :active, :blocked, :completed, :canceled],
      default: :pending
    )

    field(:last_synced_at, :utc_datetime_usec)
    field(:lock_version, :integer, default: 1)

    belongs_to(:project, Project)
    has_many(:jobs, SymphonyElixir.ControlPlane.Job)

    timestamps()
  end

  @type t :: %__MODULE__{}

  @spec changeset(t(), map()) :: Ecto.Changeset.t()
  def changeset(work_item, attrs) do
    work_item
    |> cast(attrs, [
      :project_id,
      :tracker_kind,
      :external_id,
      :identifier,
      :title,
      :description,
      :state,
      :priority,
      :url,
      :branch_name,
      :labels,
      :blocked_by,
      :tracker_snapshot,
      :orchestration_status,
      :last_synced_at
    ])
    |> validate_required([
      :project_id,
      :tracker_kind,
      :external_id,
      :identifier,
      :title,
      :state,
      :priority,
      :labels,
      :blocked_by,
      :tracker_snapshot,
      :orchestration_status
    ])
    |> validate_length(:title, max: @title_max_bytes, count: :bytes)
    |> validate_length(:url, max: @url_max_bytes, count: :bytes)
    |> validate_unique_list(:labels)
    |> validate_unique_list(:blocked_by)
    |> SecretGuard.validate_material(:title)
    |> SecretGuard.validate_material(:description)
    |> SecretGuard.validate_material(:state)
    |> SecretGuard.validate_material(:labels)
    |> SecretGuard.validate_material(:blocked_by)
    |> SecretGuard.validate_json(:tracker_snapshot)
    |> foreign_key_constraint(:project_id)
    |> foreign_key_constraint(:project_id, name: :jobs_work_item_project_fkey)
    |> unique_constraint([:project_id, :tracker_kind, :external_id])
    |> unique_constraint([:project_id, :tracker_kind, :identifier])
  end

  defp validate_unique_list(changeset, field) do
    validate_change(changeset, field, fn ^field, values ->
      if Enum.uniq(values) == values, do: [], else: [{field, "must not contain duplicate values"}]
    end)
  end
end
