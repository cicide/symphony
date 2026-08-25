defmodule SymphonyElixirWeb.HealthController do
  @moduledoc """
  Minimal unauthenticated liveness/readiness endpoint for container health checks.

  It reveals no scheduler, project, worker, or integration data.
  """

  use Phoenix.Controller, formats: [:json]

  alias Ecto.Adapters.SQL
  alias Plug.Conn
  alias SymphonyElixir.Repo
  alias SymphonyElixirWeb.Endpoint

  @spec show(Conn.t(), map()) :: Conn.t()
  def show(conn, _params) do
    case health_query().("SELECT 1", []) do
      {:ok, _result} ->
        json(conn, %{status: "ok", database: "ready"})

      {:error, _reason} ->
        conn
        |> put_status(:service_unavailable)
        |> json(%{status: "unavailable", database: "unavailable"})
    end
  end

  defp health_query do
    :symphony_elixir
    |> Application.get_env(Endpoint, [])
    |> Keyword.get(:health_query, fn statement, params ->
      SQL.query(Repo, statement, params)
    end)
  end
end
