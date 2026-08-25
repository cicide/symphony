defmodule Mix.Tasks.Symphony.Recovery.Status do
  @moduledoc """
  Prints the credential-free recovery and fencing status from PostgreSQL.

      mix symphony.recovery.status
  """

  use Mix.Task

  alias Mix.Tasks.Symphony.Recovery.Support
  alias SymphonyElixir.ControlPlane.Recovery

  @shortdoc "Show recovery and fencing status"

  @impl Mix.Task
  def run(args) do
    if args != [], do: Mix.raise("symphony.recovery.status takes no arguments")

    Support.with_repo(&Recovery.status/0)
    |> Support.print_result()
  end
end
