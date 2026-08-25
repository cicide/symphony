defmodule SymphonyElixir.ControlPlane.ManualReservationSweeper do
  @moduledoc """
  Periodically marks expired manual reservations in PostgreSQL.

  Expiration only changes coordinator state; it never releases a job or makes a
  GitHub mutation. Reconciliation remains an explicit operator action.
  """

  use GenServer

  require Logger

  alias SymphonyElixir.ControlPlane.ManualCoordination

  @default_interval_ms 30_000
  @default_initial_delay_ms 5_000

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    genserver_opts =
      case Keyword.get(opts, :name, __MODULE__) do
        nil -> []
        name -> [name: name]
      end

    GenServer.start_link(__MODULE__, opts, genserver_opts)
  end

  @impl true
  def init(opts) do
    state = %{
      service: Keyword.get(opts, :service, ManualCoordination),
      interval_ms: bounded_delay(opts, :interval_ms, @default_interval_ms)
    }

    Process.send_after(
      self(),
      :sweep,
      bounded_delay(opts, :initial_delay_ms, @default_initial_delay_ms, 0)
    )

    {:ok, state}
  end

  @impl true
  def handle_info(:sweep, state) do
    case state.service.expire_stale_reservations() do
      {:ok, _count} -> :ok
      {:error, reason} -> Logger.warning("Manual reservation expiration failed: #{error_code(reason)}")
    end

    Process.send_after(self(), :sweep, state.interval_ms)
    {:noreply, state}
  rescue
    _error ->
      Logger.warning("Manual reservation expiration failed: unexpected_error")
      Process.send_after(self(), :sweep, state.interval_ms)
      {:noreply, state}
  end

  defp bounded_delay(opts, key, default, minimum \\ 1_000) do
    case Keyword.get(opts, key, default) do
      value when is_integer(value) and value >= minimum and value <= 3_600_000 -> value
      _value -> default
    end
  end

  defp error_code(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp error_code(_reason), do: "control_plane_error"
end
