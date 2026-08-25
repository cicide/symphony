defmodule SymphonyElixir.BoundedResponseTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.GitHubApp.Client, as: GitHubClient
  alias SymphonyElixir.Integrations.BoundedResponse
  alias SymphonyElixir.Linear.ControlPlaneClient, as: LinearClient
  alias SymphonyElixir.Slack.Client, as: SlackClient

  import Plug.Conn

  @limit 8

  test "accepts exact-limit content-length and chunked responses" do
    assert {:ok, %{status: 200, body: "12345678"}} =
             bounded_request(200, [{"content-length", "8"}], ["12345678"])

    assert {:ok, %{status: 200, body: "12345678"}} =
             bounded_request(200, [], ["1234", "5678"])
  end

  test "rejects content-length and chunked responses one byte above the cap" do
    content_length_result =
      bounded_request(200, [{"content-length", "9"}], ["sensitive-response"])

    chunked_result = bounded_request(200, [], ["1234", "5678", "s"])

    assert content_length_result == {:error, :bounded_response_rejected}
    assert chunked_result == {:error, :bounded_response_rejected}
    refute inspect(content_length_result) =~ "sensitive-response"
  end

  test "enforces the cap for non-success statuses" do
    result = bounded_request(429, [], ["12345678", "provider-secret"])
    assert result == {:error, :bounded_response_rejected}
    refute inspect(result) =~ "provider-secret"
  end

  test "rejects malformed and duplicate content-length fields" do
    for headers <- [
          [{"content-length", "not-a-number"}],
          [{"content-length", "8, 8"}],
          [{"content-length", "8"}, {"content-length", "8"}]
        ] do
      assert {:error, :bounded_response_rejected} = bounded_request(200, headers, ["12345678"])
    end
  end

  test "decodes JSON only after the complete bounded body" do
    body = Jason.encode!(%{"ok" => true})

    assert {:ok, %{body: %{"ok" => true}}} =
             bounded_request(200, [{"content-type", "application/json"}], [body],
               max_bytes: byte_size(body),
               decode_json: true
             )

    assert {:error, :bounded_response_invalid_json} =
             bounded_request(200, [{"content-type", "application/json"}], ["{"], decode_json: true)
  end

  test "forces raw streaming options and an absolute timeout" do
    opts =
      BoundedResponse.request_options(
        compressed: true,
        decode_body: true,
        raw: false,
        retry: true,
        receive_timeout: :infinity,
        connect_options: [timeout: :infinity],
        request_timeout: :infinity
      )

    assert opts[:compressed] == false
    assert opts[:decode_body] == false
    assert opts[:raw] == true
    assert opts[:retry] == false
    assert opts[:receive_timeout] == 30_000
    assert opts[:connect_options] == [timeout: 30_000]
    assert opts[:request_timeout] == 30_000
  end

  test "provider defaults enforce their assigned raw response caps" do
    assert {:ok, github} =
             GitHubClient.new(
               app_id: "app",
               installation_id: 1,
               private_key_pem: "not-used-by-transport-test"
             )

    assert {:ok, linear} = LinearClient.new(String.duplicate("a", 32))
    assert {:ok, slack} = SlackClient.new("https://hooks.slack.com/services/T/B/secret")

    for {request_fun, max_bytes} <- [
          {github.request_fun, 2 * 1_024 * 1_024},
          {linear.request_fun, 4 * 1_024 * 1_024},
          {slack.request_fun, 64 * 1_024}
        ] do
      plug = fn conn ->
        conn
        |> put_resp_header("content-length", Integer.to_string(max_bytes + 1))
        |> send_resp(200, "")
      end

      assert {:error, :bounded_response_rejected} =
               request_fun.(
                 method: :get,
                 url: "https://provider.invalid/test",
                 plug: plug
               )
    end
  end

  defp bounded_request(status, headers, chunks, opts \\ []) do
    max_bytes = Keyword.get(opts, :max_bytes, @limit)
    decode_json? = Keyword.get(opts, :decode_json, false)

    plug = fn conn ->
      conn = %{conn | resp_headers: headers}
      send_chunks(conn, status, chunks)
    end

    BoundedResponse.request(
      [method: :get, url: "https://provider.invalid/test", plug: plug],
      max_bytes,
      decode_json: decode_json?
    )
  end

  defp send_chunks(conn, status, [body]), do: send_resp(conn, status, body)

  defp send_chunks(conn, status, chunks) do
    conn = send_chunked(conn, status)

    Enum.reduce(chunks, conn, fn chunk, conn ->
      {:ok, conn} = chunk(conn, chunk)
      conn
    end)
  end
end
