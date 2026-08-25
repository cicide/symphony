defmodule SymphonyElixir.ControlPlane.WorkerRepositoryScope do
  @moduledoc """
  Operator-provisioned repository authorization for one native worker.
  """

  use Ecto.Schema
  import Ecto.Changeset
  import Ecto.Query

  alias SymphonyElixir.ControlPlane.Repository
  alias SymphonyElixir.ControlPlane.Worker
  alias SymphonyElixir.Repo

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  @timestamps_opts [type: :utc_datetime_usec, updated_at: false]
  @maximum_repository_scopes 100

  schema "worker_repository_scopes" do
    belongs_to(:worker, Worker)
    belongs_to(:repository, Repository)

    timestamps()
  end

  @type t :: %__MODULE__{}

  @doc false
  @spec maximum_repository_scopes() :: pos_integer()
  def maximum_repository_scopes, do: @maximum_repository_scopes

  @spec changeset(t(), map()) :: Ecto.Changeset.t()
  def changeset(scope, attrs) do
    scope
    |> cast(attrs, [:worker_id, :repository_id])
    |> validate_required([:worker_id, :repository_id])
    |> foreign_key_constraint(:worker_id)
    |> foreign_key_constraint(:repository_id)
    |> unique_constraint([:worker_id, :repository_id])
  end

  @doc false
  @spec normalize_repository_ids(term(), keyword()) ::
          {:ok, [Ecto.UUID.t()]} | {:error, :invalid_worker_repository_scope}
  def normalize_repository_ids(value, opts \\ []) do
    allow_empty? = Keyword.get(opts, :allow_empty, true)

    with true <- is_list(value),
         true <- allow_empty? or value != [],
         true <- length(value) <= @maximum_repository_scopes,
         {:ok, repository_ids} <- cast_repository_ids(value),
         true <- Enum.uniq(repository_ids) == repository_ids do
      {:ok, Enum.sort(repository_ids)}
    else
      _invalid -> {:error, :invalid_worker_repository_scope}
    end
  end

  @doc false
  @spec insert_all!(Ecto.UUID.t(), [Ecto.UUID.t()]) :: [t()] | no_return()
  def insert_all!(worker_id, repository_ids) when is_list(repository_ids) do
    unless Repo.in_transaction?(),
      do: raise("worker repository scopes require a database transaction")

    repositories =
      Repository
      |> where([repository], repository.id in ^repository_ids)
      |> order_by([repository], asc: repository.id)
      |> lock("FOR KEY SHARE")
      |> Repo.all()

    if Enum.map(repositories, & &1.id) != repository_ids,
      do: Repo.rollback(:invalid_worker_repository_scope)

    Enum.map(repository_ids, fn repository_id ->
      %__MODULE__{}
      |> changeset(%{worker_id: worker_id, repository_id: repository_id})
      |> insert_or_rollback()
    end)
  end

  defp cast_repository_ids(values) do
    Enum.reduce_while(values, {:ok, []}, fn value, {:ok, ids} ->
      case Ecto.UUID.cast(value) do
        {:ok, id} -> {:cont, {:ok, [id | ids]}}
        :error -> {:halt, {:error, :invalid_worker_repository_scope}}
      end
    end)
    |> case do
      {:ok, ids} -> {:ok, Enum.reverse(ids)}
      error -> error
    end
  end

  defp insert_or_rollback(changeset) do
    case Repo.insert(changeset) do
      {:ok, scope} -> scope
      {:error, changeset} -> Repo.rollback(changeset)
    end
  end
end
