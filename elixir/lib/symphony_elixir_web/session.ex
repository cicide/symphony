defmodule SymphonyElixirWeb.Session do
  @moduledoc """
  Applies runtime cookie security options while retaining a stable signing key
  and salt for Phoenix and LiveView session verification.
  """

  @behaviour Plug

  alias SymphonyElixirWeb.Endpoint

  @impl Plug
  @spec init(keyword()) :: keyword()
  def init(base_options), do: base_options

  @impl Plug
  @spec call(Plug.Conn.t(), keyword()) :: Plug.Conn.t()
  def call(conn, base_options) do
    runtime_options =
      :symphony_elixir
      |> Application.get_env(Endpoint, [])
      |> Keyword.get(:session_options, [])

    options = base_options |> Keyword.merge(runtime_options) |> Plug.Session.init()
    Plug.Session.call(conn, options)
  end
end
