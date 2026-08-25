defmodule SymphonyElixir.DataCase do
  @moduledoc false

  use ExUnit.CaseTemplate

  alias Ecto.Adapters.SQL
  alias Ecto.Adapters.SQL.Sandbox
  alias SymphonyElixir.Repo

  using do
    quote do
      alias SymphonyElixir.Repo

      import Ecto
      import Ecto.Changeset
      import Ecto.Query
      import SymphonyElixir.DataCase, only: [delete_audit_events!: 1]
    end
  end

  setup tags do
    owner = Sandbox.start_owner!(Repo, shared: not tags[:async])
    on_exit(fn -> Sandbox.stop_owner(owner) end)
    :ok
  end

  @doc false
  @spec delete_audit_events!(Ecto.Queryable.t()) :: non_neg_integer()
  def delete_audit_events!(queryable) do
    {:ok, deleted_count} =
      Repo.transaction(fn ->
        SQL.query!(Repo, "LOCK TABLE public.audit_events IN ACCESS EXCLUSIVE MODE", [])
        SQL.query!(Repo, "ALTER TABLE public.audit_events DISABLE TRIGGER audit_events_append_only_rows", [])
        {count, nil} = Repo.delete_all(queryable)
        SQL.query!(Repo, "ALTER TABLE public.audit_events ENABLE TRIGGER audit_events_append_only_rows", [])
        count
      end)

    deleted_count
  end
end
