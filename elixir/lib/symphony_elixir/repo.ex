defmodule SymphonyElixir.Repo do
  @moduledoc """
  PostgreSQL repository for durable Symphony control-plane state.
  """

  use Ecto.Repo,
    otp_app: :symphony_elixir,
    adapter: Ecto.Adapters.Postgres
end
