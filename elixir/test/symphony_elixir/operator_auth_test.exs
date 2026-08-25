defmodule SymphonyElixir.OperatorAuthTest do
  use ExUnit.Case, async: false

  import Plug.Conn
  import Plug.Test

  alias SymphonyElixirWeb.OperatorAuth

  setup do
    original = Application.get_env(:symphony_elixir, :operator_auth)

    on_exit(fn ->
      if is_nil(original) do
        Application.delete_env(:symphony_elixir, :operator_auth)
      else
        Application.put_env(:symphony_elixir, :operator_auth, original)
      end
    end)

    :ok
  end

  test "requires valid credentials for dashboard and operator API paths" do
    Application.put_env(:symphony_elixir, :operator_auth,
      enabled: true,
      username: "operator",
      password: "correct horse battery staple"
    )

    rejected = conn(:get, "/api/v1/state") |> OperatorAuth.call([])
    assert rejected.halted
    assert rejected.status == 401

    assert get_resp_header(rejected, "www-authenticate") == [
             ~s(Basic realm="Symphony", charset="UTF-8")
           ]

    accepted =
      conn(:get, "/")
      |> put_req_header("authorization", Plug.BasicAuth.encode_basic_auth("operator", "correct horse battery staple"))
      |> OperatorAuth.call([])

    refute accepted.halted
    assert accepted.assigns.operator_authenticated
    assert accepted.assigns.operator_name == "operator"
  end

  test "exempts only GET and HEAD health requests plus worker endpoints" do
    Application.put_env(:symphony_elixir, :operator_auth,
      enabled: true,
      username: "operator",
      password: "password"
    )

    refute (conn(:get, "/healthz") |> OperatorAuth.call([])).halted
    refute (conn(:head, "/healthz") |> OperatorAuth.call([])).halted

    rejected_health_post = conn(:post, "/healthz") |> OperatorAuth.call([])
    assert rejected_health_post.halted
    assert rejected_health_post.status == 401

    refute (conn(:post, "/api/v1/worker/heartbeat") |> OperatorAuth.call([])).halted
  end

  test "is inert when disabled" do
    Application.put_env(:symphony_elixir, :operator_auth, enabled: false)
    refute (conn(:get, "/") |> OperatorAuth.call([])).halted
  end

  test "fails closed when enabled without a configured credential" do
    Application.put_env(:symphony_elixir, :operator_auth, enabled: true)

    assert_raise RuntimeError, ~r/username is required/, fn ->
      conn(:get, "/")
      |> put_req_header("authorization", Plug.BasicAuth.encode_basic_auth("operator", "password"))
      |> OperatorAuth.call([])
    end
  end

  test "fails closed when the configured username cannot identify a manual reservation owner" do
    Application.put_env(:symphony_elixir, :operator_auth,
      enabled: true,
      username: "invalid operator",
      password: "password"
    )

    assert_raise RuntimeError, ~r/username is invalid/, fn ->
      conn(:get, "/")
      |> put_req_header(
        "authorization",
        Plug.BasicAuth.encode_basic_auth("invalid operator", "password")
      )
      |> OperatorAuth.call([])
    end
  end
end
