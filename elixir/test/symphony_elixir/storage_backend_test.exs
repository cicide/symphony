defmodule SymphonyElixir.StorageBackendTest do
  use ExUnit.Case, async: true

  @forbidden ~r/ecto_sqlite3|exqlite|sqlitex|Ecto\.Adapters\.SQLite3|:sqlite\b/i

  test "runtime and dependency configuration use PostgreSQL only" do
    root = Path.expand("../..", __DIR__)

    candidates =
      ["mix.exs", "mix.lock"] ++
        Enum.flat_map(["config", "lib", "priv/repo"], fn directory ->
          Path.wildcard(Path.join([root, directory, "**", "*.*"]))
        end)

    violations =
      candidates
      |> Enum.uniq()
      |> Enum.filter(fn path ->
        File.regular?(path) and
          path
          |> File.read!()
          |> then(&Regex.match?(@forbidden, &1))
      end)
      |> Enum.map(&Path.relative_to(&1, root))

    assert violations == []
  end
end
