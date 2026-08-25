defmodule SymphonyElixir.WorkerAuthTest do
  use ExUnit.Case, async: false

  import Plug.Conn
  import Plug.Test

  alias SymphonyElixirWeb.Endpoint
  alias SymphonyElixirWeb.WorkerAuth

  defmodule BodyReadAdapter do
    @behaviour Plug.Conn.Adapter

    alias Plug.Adapters.Test.Conn, as: TestConn

    def read_req_body(%{owner: owner} = state, opts) do
      send(owner, :worker_request_body_read)
      TestConn.read_req_body(state, opts)
    end

    defdelegate send_resp(state, status, headers, body), to: TestConn
    defdelegate send_file(state, status, headers, path, offset, length), to: TestConn
    defdelegate send_chunked(state, status, headers), to: TestConn
    defdelegate chunk(state, body), to: TestConn
    defdelegate push(state, path, headers), to: TestConn
    defdelegate inform(state, status, headers), to: TestConn
    defdelegate upgrade(state, protocol, opts), to: TestConn
    defdelegate get_peer_data(state), to: TestConn
    defdelegate get_sock_data(state), to: TestConn
    defdelegate get_ssl_data(state), to: TestConn
    defdelegate get_http_protocol(state), to: TestConn
  end

  defmodule ErrorCatchingEndpoint do
    use Plug.Builder
    use Plug.ErrorHandler

    import Plug.Conn

    plug(SymphonyElixirWeb.Endpoint)

    @impl Plug.ErrorHandler
    def handle_errors(conn, _error), do: send_resp(conn, conn.status, "")
  end

  setup do
    endpoint_config = Application.get_env(:symphony_elixir, Endpoint, [])
    operator_auth = Application.get_env(:symphony_elixir, :operator_auth)

    if is_nil(Process.whereis(Endpoint)), do: start_supervised!(Endpoint)

    on_exit(fn ->
      Application.put_env(:symphony_elixir, Endpoint, endpoint_config)

      if is_nil(operator_auth) do
        Application.delete_env(:symphony_elixir, :operator_auth)
      else
        Application.put_env(:symphony_elixir, :operator_auth, operator_auth)
      end
    end)

    :ok
  end

  test "assigns the worker returned for a valid bearer credential" do
    parent = self()
    worker = %{id: "worker-1", name: "macbook", credential_generation: 7}

    put_authenticator(fn token ->
      send(parent, {:token, token})
      {:ok, worker}
    end)

    conn =
      conn(:post, "/api/v1/worker/heartbeat")
      |> put_req_header("authorization", "Bearer " <> String.duplicate("a", 32))
      |> WorkerAuth.call([])

    refute conn.halted
    assert conn.assigns.worker == worker
    assert conn.assigns.worker_auth == %{worker_id: "worker-1", credential_generation: 7}
    assert_receive {:token, token}
    assert token == String.duplicate("a", 32)
  end

  test "endpoint rejects missing and invalid bearer credentials without reading their bodies" do
    put_authenticator(fn _token -> {:error, :invalid_token} end)

    for authorization <- [nil, "Bearer " <> String.duplicate("x", 32)] do
      request =
        conn(:post, "/api/v1/worker/heartbeat", ~s({"malformed":))
        |> put_req_header("content-type", "application/json")
        |> maybe_put_authorization(authorization)
        |> monitor_body_reads()

      response = Endpoint.call(request, [])

      assert response.status == 401
      refute_received :worker_request_body_read
    end
  end

  test "valid bearer authentication runs once across endpoint and router" do
    parent = self()
    worker = %{id: "worker-1", name: "macbook", credential_generation: 7}

    put_authenticator(fn token ->
      send(parent, {:endpoint_authentication, token})
      {:ok, worker}
    end)

    token = String.duplicate("a", 32)

    response =
      conn(:put, "/api/v1/worker/registration", "{}")
      |> put_req_header("authorization", "Bearer " <> token)
      |> put_req_header("content-type", "application/json")
      |> Endpoint.call([])

    assert response.status == 422
    assert_receive {:endpoint_authentication, ^token}
    refute_receive {:endpoint_authentication, _duplicate}
  end

  test "valid bearer credentials parse malformed JSON as a 400 response" do
    put_authenticator(fn _token ->
      {:ok, %{id: "worker-1", name: "macbook", credential_generation: 7}}
    end)

    request =
      conn(:post, "/api/v1/worker/heartbeat", ~s({"malformed":))
      |> put_req_header("authorization", "Bearer " <> String.duplicate("a", 32))
      |> put_req_header("content-type", "application/json")
      |> monitor_body_reads()

    %{adapter: {BodyReadAdapter, %{ref: response_ref}}} = request

    assert_raise Plug.Parsers.ParseError, fn ->
      ErrorCatchingEndpoint.call(request, [])
    end

    assert_receive {^response_ref, {400, _headers, "Bad Request"}}
    assert_received :worker_request_body_read
  end

  test "non-GET health requests authenticate before their bodies are parsed" do
    Application.put_env(:symphony_elixir, :operator_auth,
      enabled: true,
      username: "operator",
      password: "correct horse battery staple"
    )

    response =
      conn(:post, "/healthz", ~s({"malformed":))
      |> put_req_header("content-type", "application/json")
      |> monitor_body_reads()
      |> Endpoint.call([])

    assert response.status == 401
    refute_received :worker_request_body_read
  end

  test "rejects an authenticator result without a positive credential generation" do
    put_authenticator(fn _token -> {:ok, %{id: "worker-1", name: "macbook"}} end)

    assert_rejected(
      conn(:post, "/api/v1/worker/heartbeat")
      |> put_req_header("authorization", "Bearer " <> String.duplicate("a", 32))
    )
  end

  test "rejects missing, short, duplicate, and invalid credentials without calling the authenticator" do
    put_authenticator(fn _token -> flunk("authenticator must not receive malformed credentials") end)

    assert_rejected(conn(:post, "/api/v1/worker/heartbeat"))

    assert_rejected(
      conn(:post, "/api/v1/worker/heartbeat")
      |> put_req_header("authorization", "Bearer short")
    )

    assert_rejected(
      conn(:post, "/api/v1/worker/heartbeat")
      |> put_req_header("authorization", "Bearer " <> String.duplicate("a", 32))
      |> prepend_req_headers([{"authorization", "Bearer " <> String.duplicate("b", 32)}])
    )

    put_authenticator(fn _token -> {:error, :invalid_token} end)

    assert_rejected(
      conn(:post, "/api/v1/worker/heartbeat")
      |> put_req_header("authorization", "Bearer " <> String.duplicate("a", 32))
    )
  end

  test "distinguishes a database outage from an invalid credential" do
    put_authenticator(fn _token -> {:error, :unavailable} end)

    conn =
      conn(:post, "/api/v1/worker/heartbeat")
      |> put_req_header("authorization", "Bearer " <> String.duplicate("a", 32))
      |> WorkerAuth.call([])

    assert conn.halted
    assert conn.status == 503
  end

  defp put_authenticator(authenticator) do
    config =
      :symphony_elixir
      |> Application.get_env(Endpoint, [])
      |> Keyword.put(:worker_authenticator, authenticator)

    Application.put_env(:symphony_elixir, Endpoint, config)
  end

  defp maybe_put_authorization(conn, nil), do: conn
  defp maybe_put_authorization(conn, authorization), do: put_req_header(conn, "authorization", authorization)

  defp monitor_body_reads(%Plug.Conn{adapter: {Plug.Adapters.Test.Conn, state}} = conn) do
    %{conn | adapter: {BodyReadAdapter, state}}
  end

  defp assert_rejected(conn) do
    rejected = WorkerAuth.call(conn, [])
    assert rejected.halted
    assert rejected.status == 401
    assert get_resp_header(rejected, "www-authenticate") == ["Bearer"]
  end
end
