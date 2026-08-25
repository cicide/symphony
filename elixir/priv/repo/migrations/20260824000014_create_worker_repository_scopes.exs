defmodule SymphonyElixir.Repo.Migrations.CreateWorkerRepositoryScopes do
  use Ecto.Migration

  def change do
    create table(:worker_repository_scopes, primary_key: false) do
      add(:id, :binary_id, primary_key: true)
      add(:worker_id, references(:workers, type: :binary_id, on_delete: :delete_all), null: false)

      add(:repository_id, references(:repositories, type: :binary_id, on_delete: :delete_all), null: false)

      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    create(unique_index(:worker_repository_scopes, [:worker_id, :repository_id]))
    create(index(:worker_repository_scopes, [:repository_id, :worker_id]))
  end
end
