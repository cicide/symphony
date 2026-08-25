defmodule SymphonyElixir.Repo.Migrations.AddOperatorMessageIdempotency do
  use Ecto.Migration

  def change do
    create(
      unique_index(:messages, [:client_message_id],
        where: "run_id IS NULL AND client_message_id IS NOT NULL",
        name: :messages_operator_client_id_unique
      )
    )
  end
end
