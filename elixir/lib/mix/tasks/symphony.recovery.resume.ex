defmodule Mix.Tasks.Symphony.Recovery.Resume do
  @moduledoc """
  Resumes worker authorization and provider traffic after an offline epoch bump
  and explicit reconciliation of restored external-provider state.

      mix symphony.recovery.resume \
        --expected-epoch 2 \
        --actor owner:local \
        --confirm-control-plane-stopped \
        --confirm-provider-state-reconciled \
        --confirm-enable-provider-writes
  """

  use Mix.Task

  alias Mix.Tasks.Symphony.Recovery.Support
  alias SymphonyElixir.ControlPlane.Recovery

  @shortdoc "Resume after fenced recovery reconciliation"

  @impl Mix.Task
  def run(args) do
    {opts, remaining, invalid} =
      OptionParser.parse(args,
        strict: [
          expected_epoch: :string,
          actor: :string,
          confirm_control_plane_stopped: :boolean,
          confirm_provider_state_reconciled: :boolean,
          confirm_enable_provider_writes: :boolean
        ]
      )

    if remaining != [] or invalid != [], do: Mix.raise("Invalid recovery.resume arguments")

    Support.require_confirmation(
      opts,
      :confirm_control_plane_stopped,
      "--confirm-control-plane-stopped"
    )

    Support.require_confirmation(
      opts,
      :confirm_provider_state_reconciled,
      "--confirm-provider-state-reconciled"
    )

    Support.require_confirmation(
      opts,
      :confirm_enable_provider_writes,
      "--confirm-enable-provider-writes"
    )

    epoch = Support.parse_epoch(opts[:expected_epoch])
    actor = Support.require_actor(opts[:actor])

    Support.with_repo(fn -> Recovery.resume(epoch, actor) end)
    |> Support.print_result()
  end
end
