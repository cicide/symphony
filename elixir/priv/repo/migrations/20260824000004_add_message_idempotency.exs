defmodule SymphonyElixir.Repo.Migrations.AddMessageIdempotency do
  use Ecto.Migration

  def change do
    alter table(:messages) do
      add(:client_message_id, :string)
    end

    create(
      unique_index(:messages, [:run_id, :client_message_id],
        where: "client_message_id IS NOT NULL",
        name: :messages_run_client_id_unique
      )
    )

    create(
      constraint(:messages, :messages_client_message_id_check,
        check:
          "client_message_id IS NULL OR client_message_id ~ " <>
            "'^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$'"
      )
    )
  end
end
