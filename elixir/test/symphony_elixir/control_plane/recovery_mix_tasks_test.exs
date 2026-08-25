defmodule SymphonyElixir.ControlPlane.RecoveryMixTasksTest do
  use SymphonyElixir.DataCase, async: false

  alias Mix.Tasks.Symphony.Recovery.BumpEpoch
  alias Mix.Tasks.Symphony.Recovery.Enter
  alias Mix.Tasks.Symphony.Recovery.ReconcileMigration
  alias Mix.Tasks.Symphony.Recovery.Resume

  test "recovery entry requires both offline confirmations" do
    assert_raise Mix.Error, ~r/--confirm-control-plane-stopped is required/, fn ->
      Enter.run(["--expected-epoch", "1", "--actor", "owner:test"])
    end

    assert_raise Mix.Error, ~r/--confirm-enter-maintenance is required/, fn ->
      Enter.run([
        "--expected-epoch",
        "1",
        "--actor",
        "owner:test",
        "--confirm-control-plane-stopped"
      ])
    end
  end

  test "epoch bump requires explicit worker invalidation confirmation" do
    assert_raise Mix.Error, ~r/--confirm-invalidate-workers is required/, fn ->
      BumpEpoch.run([
        "--expected-epoch",
        "1",
        "--actor",
        "owner:test",
        "--confirm-control-plane-stopped"
      ])
    end
  end

  test "resume requires provider reconciliation and provider-write confirmation" do
    assert_raise Mix.Error, ~r/--confirm-provider-state-reconciled is required/, fn ->
      Resume.run([
        "--expected-epoch",
        "2",
        "--actor",
        "owner:test",
        "--confirm-control-plane-stopped"
      ])
    end

    assert_raise Mix.Error, ~r/--confirm-enable-provider-writes is required/, fn ->
      Resume.run([
        "--expected-epoch",
        "2",
        "--actor",
        "owner:test",
        "--confirm-control-plane-stopped",
        "--confirm-provider-state-reconciled"
      ])
    end
  end

  test "failed migration reconciliation requires every explicit confirmation" do
    base_args = ["--actor", "owner:test", "--confirm-control-plane-stopped"]

    assert_raise Mix.Error, ~r/--confirm-schema-and-backup-reconciled is required/, fn ->
      ReconcileMigration.run(base_args)
    end

    assert_raise Mix.Error, ~r/--confirm-clear-migration-latch is required/, fn ->
      ReconcileMigration.run(base_args ++ ["--confirm-schema-and-backup-reconciled"])
    end
  end

  test "failed migration reconciliation requires a positive expected epoch" do
    args = [
      "--actor",
      "owner:test",
      "--confirm-control-plane-stopped",
      "--confirm-schema-and-backup-reconciled",
      "--confirm-clear-migration-latch"
    ]

    assert_raise Mix.Error, ~r/--expected-epoch is required/, fn ->
      ReconcileMigration.run(args)
    end

    assert_raise Mix.Error, ~r/--expected-epoch must be a positive integer/, fn ->
      ReconcileMigration.run(["--expected-epoch", "0" | args])
    end
  end

  test "failed migration reconciliation verifies the expected database epoch" do
    assert_raise Mix.Error, ~r/migration_reconciliation_not_required/, fn ->
      ReconcileMigration.run(reconciliation_args("1"))
    end

    assert_raise Mix.Error, ~r/system_fencing_epoch_mismatch/, fn ->
      ReconcileMigration.run(reconciliation_args("2"))
    end
  end

  defp reconciliation_args(epoch) do
    [
      "--expected-epoch",
      epoch,
      "--actor",
      "owner:test",
      "--confirm-control-plane-stopped",
      "--confirm-schema-and-backup-reconciled",
      "--confirm-clear-migration-latch"
    ]
  end
end
