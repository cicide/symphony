defmodule SymphonyElixirWeb.RuntimePath do
  @moduledoc """
  Routes the control-plane runtime root to its PostgreSQL-backed dashboard while
  preserving the upstream dashboard at `/` in legacy mode.
  """

  @behaviour Plug

  @impl Plug
  @spec init(keyword()) :: keyword()
  def init(opts), do: opts

  @impl Plug
  @spec call(Plug.Conn.t(), keyword()) :: Plug.Conn.t()
  def call(%Plug.Conn{path_info: []} = conn, _opts) do
    if Application.get_env(:symphony_elixir, :runtime_mode, :legacy) == :control_plane do
      %{conn | path_info: ["control-plane"]}
    else
      conn
    end
  end

  def call(%Plug.Conn{} = conn, _opts), do: conn
end
