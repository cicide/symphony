defmodule SymphonyElixir.Repo.Migrations.AddCoordinationContextManifests do
  use Ecto.Migration

  def up do
    alter table(:runs) do
      add(:coordination_context_manifest, :map, null: false, default: %{})
    end

    create(
      constraint(:runs, :runs_coordination_context_manifest_check,
        check:
          "jsonb_typeof(coordination_context_manifest) = 'object' AND " <>
            "octet_length(coordination_context_manifest::text) <= 32768"
      )
    )

    alter table(:manual_reservations) do
      add(:coordination_context_manifest, :map, null: false, default: %{})
    end

    create(
      constraint(:manual_reservations, :manual_reservations_coordination_context_manifest_check,
        check:
          "jsonb_typeof(coordination_context_manifest) = 'object' AND " <>
            "octet_length(coordination_context_manifest::text) <= 16384"
      )
    )
  end

  def down do
    drop(
      constraint(
        :manual_reservations,
        :manual_reservations_coordination_context_manifest_check
      )
    )

    alter table(:manual_reservations) do
      remove(:coordination_context_manifest)
    end

    drop(constraint(:runs, :runs_coordination_context_manifest_check))

    alter table(:runs) do
      remove(:coordination_context_manifest)
    end
  end
end
