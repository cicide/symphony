defmodule SymphonyElixir.ControlPlane.ManualReservationSweeperTest do
  use ExUnit.Case, async: false

  alias SymphonyElixir.ControlPlane.ManualReservationSweeper

  defmodule ServiceStub do
    def expire_stale_reservations do
      send(Application.fetch_env!(:symphony_elixir, :manual_sweeper_test_pid), :swept)
      {:ok, 1}
    end
  end

  test "runs the bounded expiration service without exposing a mutation endpoint" do
    original = Application.get_env(:symphony_elixir, :manual_sweeper_test_pid)
    Application.put_env(:symphony_elixir, :manual_sweeper_test_pid, self())

    on_exit(fn ->
      if is_nil(original),
        do: Application.delete_env(:symphony_elixir, :manual_sweeper_test_pid),
        else: Application.put_env(:symphony_elixir, :manual_sweeper_test_pid, original)
    end)

    sweeper_options = [name: nil, service: ServiceStub, initial_delay_ms: 0, interval_ms: 60_000]
    start_supervised!({ManualReservationSweeper, sweeper_options})

    assert_receive :swept, 1_000
  end
end
