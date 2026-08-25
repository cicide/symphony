defmodule SymphonyElixir.ControlPlane.PostgresIdentifierTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.ControlPlane.PostgresIdentifier

  test "quotes a strictly validated configurable role" do
    assert PostgresIdentifier.quote!("symphony_app", "SYMPHONY_APP_ROLE") ==
             ~s("symphony_app")

    max_length_identifier = "a" <> String.duplicate("0", 62)

    assert PostgresIdentifier.quote!(max_length_identifier, "SYMPHONY_APP_ROLE") ==
             ~s("#{max_length_identifier}")
  end

  test "rejects malformed and injection-shaped role identifiers" do
    invalid_identifiers = [
      nil,
      "",
      "0runtime",
      "Runtime",
      "runtime-role",
      " runtime",
      "runtime ",
      ~s(runtime"role),
      "runtime; DROP ROLE migrator",
      "a" <> String.duplicate("0", 63)
    ]

    for identifier <- invalid_identifiers do
      assert_raise ArgumentError,
                   ~r/SYMPHONY_APP_ROLE must be a lowercase PostgreSQL identifier/,
                   fn ->
                     PostgresIdentifier.quote!(identifier, "SYMPHONY_APP_ROLE")
                   end
    end
  end
end
