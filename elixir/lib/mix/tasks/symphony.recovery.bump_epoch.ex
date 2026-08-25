defmodule Mix.Tasks.Symphony.Recovery.BumpEpoch do
  @moduledoc """
  Invalidates all pre-recovery worker credentials, job leases, and outbox
  claims by advancing the singleton fencing epoch while the coordinator is
  stopped.

      mix symphony.recovery.bump_epoch \
        --expected-epoch 1 \
        --actor owner:local \
        --confirm-control-plane-stopped \
        --confirm-invalidate-workers
  """

  use Mix.Task

  alias Mix.Tasks.Symphony.Recovery.Support
  alias SymphonyElixir.ControlPlane.Recovery

  @shortdoc "Advance the offline recovery fencing epoch"

  @impl Mix.Task
  def run(args) do
    {opts, remaining, invalid} =
      OptionParser.parse(args,
        strict: [
          expected_epoch: :string,
          actor: :string,
          confirm_control_plane_stopped: :boolean,
          confirm_invalidate_workers: :boolean
        ]
      )

    if remaining != [] or invalid != [], do: Mix.raise("Invalid recovery.bump_epoch arguments")

    Support.require_confirmation(
      opts,
      :confirm_control_plane_stopped,
      "--confirm-control-plane-stopped"
    )

    Support.require_confirmation(
      opts,
      :confirm_invalidate_workers,
      "--confirm-invalidate-workers"
    )

    epoch = Support.parse_epoch(opts[:expected_epoch])
    actor = Support.require_actor(opts[:actor])

    Support.with_repo(fn -> Recovery.bump_epoch(epoch, actor) end)
    |> Support.print_result()
  end
end
