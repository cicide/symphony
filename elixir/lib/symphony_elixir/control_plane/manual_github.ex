defmodule SymphonyElixir.ControlPlane.ManualGitHub do
  @moduledoc """
  Fixed, repository-scoped GitHub operations used by manual handoff workflows.

  The adapter accepts a persisted reservation rather than caller-provided GitHub
  identity. Tests may inject a module implementing this behavior, but production
  calls remain limited to branch-head resolution and draft-PR reconciliation.
  """

  alias SymphonyElixir.ControlPlane.ManualReservation
  alias SymphonyElixir.GitHubApp.Client
  alias SymphonyElixir.GitHubApp.Client.PullRequestSnapshot

  @type branch_state :: :absent | {:present, String.t()}

  @callback branch_head(term(), ManualReservation.t()) ::
              {:ok, branch_state()} | {:error, term()}

  @callback reconcile_draft_pull_request(term(), ManualReservation.t(), String.t()) ::
              {:ok, PullRequestSnapshot.t()} | {:error, term()}

  @spec branch_head(Client.t(), ManualReservation.t()) ::
          {:ok, branch_state()} | {:error, term()}
  def branch_head(%Client{} = client, %ManualReservation{} = reservation) do
    case Client.default_branch_head(
           client,
           reservation.repository_full_name,
           reservation.github_repository_id,
           reservation.branch
         ) do
      {:ok, sha} -> {:ok, {:present, sha}}
      {:error, {:github_status, 404, _body}} -> verify_repository_access(client, reservation)
      {:error, reason} -> {:error, reason}
    end
  end

  @spec reconcile_draft_pull_request(Client.t(), ManualReservation.t(), String.t()) ::
          {:ok, PullRequestSnapshot.t()} | {:error, term()}
  def reconcile_draft_pull_request(
        %Client{} = client,
        %ManualReservation{} = reservation,
        commit_sha
      )
      when is_binary(commit_sha) do
    attrs = %{
      head: reservation.branch,
      base: reservation.base_branch,
      title: reservation.pull_request_title,
      body: reservation.pull_request_body
    }

    with {:ok, response} <-
           Client.create_or_update_draft_pull_request(
             client,
             reservation.repository_full_name,
             reservation.github_repository_id,
             attrs,
             commit_sha
           ) do
      Client.created_pull_request_snapshot(
        response,
        reservation.repository_full_name,
        reservation.github_repository_id,
        reservation.branch,
        reservation.base_branch,
        commit_sha
      )
    end
  end

  defp verify_repository_access(client, reservation) do
    case Client.default_branch_head(
           client,
           reservation.repository_full_name,
           reservation.github_repository_id,
           reservation.base_branch
         ) do
      {:ok, _base_sha} -> {:ok, :absent}
      {:error, _reason} -> {:error, :github_branch_absence_unverified}
    end
  end
end
