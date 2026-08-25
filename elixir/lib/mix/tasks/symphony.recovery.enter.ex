defmodule Mix.Tasks.Symphony.Recovery.Enter do
  @moduledoc """
  Enters database-backed recovery maintenance while the coordinator is stopped.

      mix symphony.recovery.enter \
        --expected-epoch 1 \
        --actor owner:local \
        --confirm-control-plane-stopped \
        --confirm-enter-maintenance
  """

  use Mix.Task

  alias Mix.Tasks.Symphony.Recovery.Support
  alias SymphonyElixir.ControlPlane.Recovery

  @shortdoc "Enter offline recovery maintenance"

  @impl Mix.Task
  def run(args) do
    {opts, remaining, invalid} =
      OptionParser.parse(args,
        strict: [
          expected_epoch: :string,
          actor: :string,
          confirm_control_plane_stopped: :boolean,
          confirm_enter_maintenance: :boolean
        ]
      )

    if remaining != [] or invalid != [], do: Mix.raise("Invalid recovery.enter arguments")

    Support.require_confirmation(
      opts,
      :confirm_control_plane_stopped,
      "--confirm-control-plane-stopped"
    )

    Support.require_confirmation(
      opts,
      :confirm_enter_maintenance,
      "--confirm-enter-maintenance"
    )

    epoch = Support.parse_epoch(opts[:expected_epoch])
    actor = Support.require_actor(opts[:actor])

    Support.with_repo(fn -> Recovery.enter(epoch, actor) end)
    |> Support.print_result()
  end
end
