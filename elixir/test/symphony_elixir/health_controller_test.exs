defmodule SymphonyElixir.HealthControllerTest do
  use ExUnit.Case, async: false

  import Phoenix.ConnTest

  alias SymphonyElixirWeb.HealthController

  setup do
    endpoint_config = Application.get_env(:symphony_elixir, SymphonyElixirWeb.Endpoint, [])

    on_exit(fn ->
      Application.put_env(:symphony_elixir, SymphonyElixirWeb.Endpoint, endpoint_config)
    end)

    :ok
  end

  test "health endpoint reports database readiness without exposing control-plane state" do
    put_health_query(fn "SELECT 1", [] -> {:ok, %{rows: [[1]]}} end)

    conn = HealthController.show(build_conn(), %{})

    assert json_response(conn, 200) == %{"status" => "ok", "database" => "ready"}
    refute conn.resp_body =~ "worker"
    refute conn.resp_body =~ "project"
  end

  test "health endpoint fails readiness when PostgreSQL is unavailable" do
    put_health_query(fn "SELECT 1", [] -> {:error, :econnrefused} end)

    assert json_response(HealthController.show(build_conn(), %{}), 503) == %{
             "status" => "unavailable",
             "database" => "unavailable"
           }
  end

  defp put_health_query(query) do
    config =
      :symphony_elixir
      |> Application.get_env(SymphonyElixirWeb.Endpoint, [])
      |> Keyword.put(:health_query, query)

    Application.put_env(:symphony_elixir, SymphonyElixirWeb.Endpoint, config)
  end
end
