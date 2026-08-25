defmodule SymphonyElixirWeb.OperatorAuth do
  @moduledoc """
  Protects the operator dashboard and API with a single-operator HTTP credential.

  Worker endpoints use their own bearer credentials, and the liveness endpoint
  deliberately carries no privileged state.
  """

  @behaviour Plug

  import Plug.Conn

  @safe_operator ~r/\A[A-Za-z0-9][A-Za-z0-9@._:+\/-]{0,127}\z/

  @impl Plug
  @spec init(keyword()) :: keyword()
  def init(opts), do: opts

  @impl Plug
  @spec call(Plug.Conn.t(), keyword()) :: Plug.Conn.t()
  def call(%Plug.Conn{} = conn, _opts) do
    if protected_request?(conn) and enabled?() do
      authenticate(conn)
    else
      conn
    end
  end

  @doc false
  @spec protected_request?(Plug.Conn.t()) :: boolean()
  def protected_request?(%Plug.Conn{method: method, path_info: ["healthz"]})
      when method in ["GET", "HEAD"],
      do: false

  def protected_request?(%Plug.Conn{path_info: ["api", "v1", "worker" | _rest]}), do: false
  def protected_request?(%Plug.Conn{}), do: true

  defp authenticate(conn) do
    username = config!(:username)
    password = config!(:password)

    case Plug.BasicAuth.parse_basic_auth(conn) do
      {provided_username, provided_password} ->
        if secure_match?(provided_username, username) and secure_match?(provided_password, password) do
          conn
          |> assign(:operator_authenticated, true)
          |> assign(:operator_name, username)
        else
          reject(conn)
        end

      :error ->
        reject(conn)
    end
  end

  defp enabled? do
    :symphony_elixir
    |> Application.get_env(:operator_auth, [])
    |> Keyword.get(:enabled, false)
  end

  defp config!(key) do
    value =
      :symphony_elixir
      |> Application.get_env(:operator_auth, [])
      |> Keyword.get(key)

    cond do
      not is_binary(value) or byte_size(value) == 0 ->
        raise "operator authentication #{key} is required when authentication is enabled"

      key == :username and not Regex.match?(@safe_operator, value) ->
        raise "operator authentication username is invalid"

      true ->
        value
    end
  end

  defp secure_match?(left, right) when byte_size(left) == byte_size(right) do
    Plug.Crypto.secure_compare(left, right)
  end

  defp secure_match?(_left, _right), do: false

  defp reject(conn) do
    conn
    |> put_resp_header("www-authenticate", ~s(Basic realm="Symphony", charset="UTF-8"))
    |> send_resp(:unauthorized, "Authentication required")
    |> halt()
  end
end
