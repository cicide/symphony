defmodule Mix.Tasks.Symphony.Recovery.ReconcileMigration do
  @moduledoc """
  Clears a durable failed-migration latch after explicit offline inspection.

      mix symphony.recovery.reconcile_migration \
        --expected-epoch 2 \
        --actor owner:local \
        --confirm-control-plane-stopped \
        --confirm-schema-and-backup-reconciled \
        --confirm-clear-migration-latch

  This task does not repair a schema or restore a backup. It only records the
  operator's completed reconciliation and clears the latch after independently
  acquiring the runtime advisory lock.
  """

  use Mix.Task

  alias Mix.Tasks.Symphony.Recovery.Support
  alias SymphonyElixir.ControlPlane.Recovery

  @shortdoc "Reconcile and clear a failed migration latch"

  @impl Mix.Task
  def run(args) do
    {opts, remaining, invalid} =
      OptionParser.parse(args,
        strict: [
          expected_epoch: :string,
          actor: :string,
          confirm_control_plane_stopped: :boolean,
          confirm_schema_and_backup_reconciled: :boolean,
          confirm_clear_migration_latch: :boolean
        ]
      )

    if remaining != [] or invalid != [],
      do: Mix.raise("Invalid recovery.reconcile_migration arguments")

    Support.require_confirmation(
      opts,
      :confirm_control_plane_stopped,
      "--confirm-control-plane-stopped"
    )

    Support.require_confirmation(
      opts,
      :confirm_schema_and_backup_reconciled,
      "--confirm-schema-and-backup-reconciled"
    )

    Support.require_confirmation(
      opts,
      :confirm_clear_migration_latch,
      "--confirm-clear-migration-latch"
    )

    epoch = Support.parse_epoch(opts[:expected_epoch])
    actor = Support.require_actor(opts[:actor])

    confirmations = %{
      control_plane_stopped: true,
      schema_and_backup_reconciled: true,
      clear_migration_latch: true
    }

    Support.with_repo(fn ->
      Recovery.reconcile_migration_latch(epoch, actor, confirmations)
    end)
    |> Support.print_result()
  end
end
