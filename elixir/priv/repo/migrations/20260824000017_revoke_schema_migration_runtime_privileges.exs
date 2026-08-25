defmodule SymphonyElixir.Repo.Migrations.RevokeSchemaMigrationRuntimePrivileges do
  use Ecto.Migration

  alias SymphonyElixir.ControlPlane.PostgresIdentifier

  @deployed_runtime_modes ["control_plane", "maintenance"]
  @deployed_runtime_atoms [:control_plane, :maintenance]

  def up do
    case System.get_env("SYMPHONY_APP_ROLE") do
      nil -> require_role_for_deployed_runtime!()
      app_role -> revoke_runtime_privileges(app_role)
    end
  end

  # Rolling this security boundary back must not restore migration-ledger
  # privileges. Reapplying the migration is therefore safe and idempotent.
  def down, do: :ok

  defp require_role_for_deployed_runtime! do
    configured_runtime_mode = Application.get_env(:symphony_elixir, :runtime_mode)

    if System.get_env("SYMPHONY_RUNTIME_MODE") in @deployed_runtime_modes or
         configured_runtime_mode in @deployed_runtime_atoms do
      raise "SYMPHONY_APP_ROLE is required while applying deployed control-plane migrations"
    end

    :ok
  end

  defp revoke_runtime_privileges(app_role) do
    quoted_app_role = PostgresIdentifier.quote!(app_role, "SYMPHONY_APP_ROLE")

    execute(
      ~s(REVOKE ALL PRIVILEGES ON TABLE "public"."schema_migrations" ) <>
        "FROM PUBLIC, #{quoted_app_role}"
    )
  end
end
