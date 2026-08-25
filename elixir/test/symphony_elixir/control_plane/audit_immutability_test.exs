defmodule SymphonyElixir.ControlPlane.AuditImmutabilityTest do
  use SymphonyElixir.DataCase, async: true

  alias Ecto.Adapters.SQL
  alias SymphonyElixir.ControlPlane.AuditEvent

  test "audit evidence permits append but rejects update, delete, and truncate" do
    event =
      %AuditEvent{}
      |> AuditEvent.changeset(%{
        actor: "immutability-test",
        action: "audit.appended",
        target_type: "test",
        metadata: %{"append_only" => true}
      })
      |> Repo.insert!()

    for statement <- [
          "UPDATE audit_events SET action = 'audit.changed' WHERE id = $1",
          "DELETE FROM audit_events WHERE id = $1"
        ] do
      assert_append_only_error(fn -> SQL.query!(Repo, statement, [Ecto.UUID.dump!(event.id)]) end)
    end

    assert_append_only_error(fn -> SQL.query!(Repo, "TRUNCATE TABLE audit_events", []) end)
    assert Repo.get!(AuditEvent, event.id).action == "audit.appended"
  end

  defp assert_append_only_error(operation) do
    error =
      assert_raise Postgrex.Error, fn ->
        Repo.transaction(operation, mode: :savepoint)
      end

    assert error.postgres.code == :insufficient_privilege
    assert Exception.message(error) =~ "audit_events is append-only"
  end
end
