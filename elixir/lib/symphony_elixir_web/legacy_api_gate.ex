defmodule SymphonyElixirWeb.LegacyApiGate do
  @moduledoc """
  Hides the retained observability API from the PostgreSQL control-plane runtime.

  Native worker routes remain available and pass through their independent
  bearer-authentication boundary.
  """

  @behaviour Plug

  import Plug.Conn

  @impl Plug
  @spec init(keyword()) :: keyword()
  def init(opts), do: opts

  @impl Plug
  @spec call(Plug.Conn.t(), keyword()) :: Plug.Conn.t()
  def call(%Plug.Conn{} = conn, _opts) do
    if control_plane?() and legacy_api_request?(conn) do
      conn
      |> put_resp_content_type("application/json")
      |> put_resp_header("cache-control", "no-store")
      |> send_resp(:not_found, Jason.encode!(%{error: %{code: "not_found", message: "Route not found"}}))
      |> halt()
    else
      conn
    end
  end

  defp control_plane? do
    Application.get_env(:symphony_elixir, :runtime_mode, :legacy) == :control_plane
  end

  defp legacy_api_request?(%Plug.Conn{path_info: ["api", "v1", "worker" | _rest]}), do: false
  defp legacy_api_request?(%Plug.Conn{path_info: ["api", "v1" | _rest]}), do: true
  defp legacy_api_request?(%Plug.Conn{}), do: false
end
