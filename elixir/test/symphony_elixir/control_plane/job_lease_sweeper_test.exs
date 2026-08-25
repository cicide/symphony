defmodule SymphonyElixir.ControlPlane.JobLeaseSweeperTest do
  use ExUnit.Case, async: false

  alias SymphonyElixir.ControlPlane.JobLeaseSweeper

  defmodule ServiceStub do
    @moduledoc false

    @spec reconcile_expired_job_leases() :: {:ok, 1}
    def reconcile_expired_job_leases do
      send(Application.fetch_env!(:symphony_elixir, :job_lease_sweeper_test_pid), :swept)
      {:ok, 1}
    end
  end

  test "runs independently of worker claims" do
    original = Application.get_env(:symphony_elixir, :job_lease_sweeper_test_pid)
    Application.put_env(:symphony_elixir, :job_lease_sweeper_test_pid, self())

    on_exit(fn ->
      if is_nil(original),
        do: Application.delete_env(:symphony_elixir, :job_lease_sweeper_test_pid),
        else: Application.put_env(:symphony_elixir, :job_lease_sweeper_test_pid, original)
    end)

    start_supervised!({JobLeaseSweeper, name: nil, service: ServiceStub, initial_delay_ms: 0, interval_ms: 60_000})

    assert_receive :swept, 1_000
  end
end
