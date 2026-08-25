defmodule SymphonyElixir.Repo.Migrations.AddWorkerCredentialLifecycle do
  use Ecto.Migration

  def change do
    alter table(:workers) do
      add(:credential_generation, :integer, null: false, default: 1)
      add(:registered_credential_generation, :integer, null: false, default: 1)
      add(:revoked_at, :utc_datetime_usec)
    end

    create(index(:workers, [:revoked_at]))

    create(constraint(:workers, :workers_credential_generation_check, check: "credential_generation > 0"))

    create(constraint(:workers, :workers_registered_credential_generation_check, check: "registered_credential_generation > 0 AND registered_credential_generation <= credential_generation"))
  end
end
