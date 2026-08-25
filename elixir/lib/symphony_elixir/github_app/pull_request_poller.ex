defmodule SymphonyElixir.GitHubApp.PullRequestPoller do
  @moduledoc """
  Supervised, bounded reconciliation of persisted GitHub pull requests.

  Each cycle claims a finite PostgreSQL batch, performs only the fixed read
  operations exposed by `GitHubApp.Client`, and persists normalized states or a
  fixed error code.
  """

  use GenServer

  require Logger

  alias SymphonyElixir.ControlPlane.PullRequestTracking
  alias SymphonyElixir.ControlPlane.SystemState
  alias SymphonyElixir.GitHubApp.Client, as: GitHubClient
  alias SymphonyElixir.Integrations
  alias SymphonyElixir.Repo

  @default_poll_interval_ms 30_000
  @default_initial_delay_ms 10_000
  @default_batch_size 10
  @default_claim_seconds 120
  @default_reconcile_seconds 30

  @type cycle_result :: %{claimed: non_neg_integer(), reconciled: non_neg_integer(), failed: non_neg_integer()}

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @impl true
  def init(opts) do
    with {:ok, state} <- options(opts) do
      Process.send_after(self(), :poll, state.initial_delay_ms)
      {:ok, state}
    end
  end

  @impl true
  def handle_info(:poll, state) do
    case reconcile_once(state) do
      {:ok, _result} ->
        :ok

      {:error, :outbound_providers_disabled} ->
        Logger.debug("GitHub pull request poll paused: outbound_providers_disabled")

      {:error, reason} ->
        Logger.warning("GitHub pull request poll failed: #{error_code(reason)}")
    end

    Process.send_after(self(), :poll, state.poll_interval_ms)
    {:noreply, state}
  end

  @doc """
  Runs one synchronous bounded reconciliation cycle. This is also the stable
  seam used by focused process tests.
  """
  @spec reconcile_once() :: {:ok, cycle_result()} | {:error, term()}
  def reconcile_once, do: reconcile_once([])

  @spec reconcile_once(keyword() | map()) :: {:ok, cycle_result()} | {:error, term()}
  def reconcile_once(opts) when is_list(opts) do
    with {:ok, state} <- options(opts) do
      reconcile_once(state)
    end
  end

  def reconcile_once(%{} = state) do
    provider_gate_fun =
      Map.get(state, :provider_gate_fun, &SystemState.provider_calls_allowed/0)

    case provider_gate_fun.() do
      :ok -> reconcile_allowed(state)
      {:error, reason} when is_atom(reason) -> {:error, reason}
      _invalid_gate_result -> {:error, :invalid_provider_gate_result}
    end
  rescue
    _error -> {:error, :pull_request_reconcile_failed}
  end

  def reconcile_once(_opts), do: {:error, :invalid_pull_request_poller_options}

  defp reconcile_allowed(state) do
    test_now = Map.get(state, :now)

    case PullRequestTracking.claim_due(test_now, state.batch_size, state.claim_seconds) do
      {:ok, projections} -> reconcile_claimed(projections, state)
      {:error, reason} -> {:error, reason}
    end
  end

  defp reconcile_claimed([], _state),
    do: {:ok, %{claimed: 0, reconciled: 0, failed: 0}}

  defp reconcile_claimed(projections, state) do
    case state.client_fun.() do
      {:ok, client} ->
        result = reconcile_by_repository(projections, client, state)

        {:ok, Map.put(result, :claimed, length(projections))}

      {:error, reason} ->
        code = normalize_error(reason)
        Enum.each(projections, &record_error(&1.id, code, state))
        {:ok, %{claimed: length(projections), reconciled: 0, failed: length(projections)}}

      _value ->
        Enum.each(projections, &record_error(&1.id, :github_client_unavailable, state))
        {:ok, %{claimed: length(projections), reconciled: 0, failed: length(projections)}}
    end
  end

  defp reconcile_by_repository(projections, client, state) do
    projections
    |> Repo.preload(:repository)
    |> Enum.group_by(fn projection ->
      {projection.repository.id, projection.repository.full_name}
    end)
    |> Enum.reduce(%{reconciled: 0, failed: 0}, fn repository_group, counts ->
      reconcile_repository(repository_group, client, state, counts)
    end)
  end

  defp reconcile_repository(
         {_repository_key, repository_projections},
         client,
         state,
         counts
       ) do
    repository = hd(repository_projections).repository

    case state.token_fun.(client, repository.full_name, repository.github_repository_id) do
      {:ok, token} ->
        reconcile_repository_projections(repository_projections, client, token, state, counts)

      {:error, reason} ->
        record_repository_errors(repository_projections, normalize_error(reason), state, counts)

      _value ->
        record_repository_errors(
          repository_projections,
          :invalid_github_tracking_token,
          state,
          counts
        )
    end
  end

  defp reconcile_repository_projections(projections, client, token, state, counts) do
    Enum.reduce(projections, counts, fn projection, inner_counts ->
      case reconcile_projection(projection, client, token, state) do
        :ok -> Map.update!(inner_counts, :reconciled, &(&1 + 1))
        :error -> Map.update!(inner_counts, :failed, &(&1 + 1))
      end
    end)
  end

  defp record_repository_errors(projections, code, state, counts) do
    Enum.each(projections, &record_error(&1.id, code, state))
    Map.update!(counts, :failed, &(&1 + length(projections)))
  end

  defp reconcile_projection(projection, client, token, state) do
    repository = projection.repository

    case state.status_fun.(
           client,
           token,
           repository.full_name,
           repository.github_repository_id,
           projection.number,
           projection.head_branch,
           projection.base_branch
         ) do
      {:ok, snapshot} ->
        case PullRequestTracking.record_success(
               projection.id,
               snapshot,
               Map.get(state, :now),
               state.reconcile_seconds
             ) do
          {:ok, _updated} ->
            :ok

          {:error, reason} ->
            Logger.warning("GitHub pull request projection update failed projection_id=#{projection.id}: #{error_code(reason)}")

            record_error(projection.id, normalize_error(reason), state)
            :error
        end

      {:error, reason} ->
        record_error(projection.id, normalize_error(reason), state)
        :error

      _value ->
        record_error(projection.id, :invalid_github_pull_request_response, state)
        :error
    end
  end

  defp record_error(projection_id, code, state) do
    case PullRequestTracking.record_error(projection_id, code, Map.get(state, :now)) do
      {:ok, _updated} ->
        :ok

      {:error, reason} ->
        Logger.warning("GitHub pull request error persistence failed projection_id=#{projection_id}: #{error_code(reason)}")
    end
  end

  defp options(opts) do
    configured = Application.get_env(:symphony_elixir, :github_pull_request_polling, [])

    merged =
      configured
      |> Keyword.merge(opts)
      |> Keyword.put_new(:poll_interval_ms, @default_poll_interval_ms)
      |> Keyword.put_new(:initial_delay_ms, @default_initial_delay_ms)
      |> Keyword.put_new(:batch_size, @default_batch_size)
      |> Keyword.put_new(:claim_seconds, @default_claim_seconds)
      |> Keyword.put_new(:reconcile_seconds, @default_reconcile_seconds)
      |> Keyword.put_new(:client_fun, &Integrations.github_client/0)
      |> Keyword.put_new(:token_fun, &GitHubClient.pull_request_tracking_token/3)
      |> Keyword.put_new(:status_fun, &GitHubClient.pull_request_status_with_token/7)
      |> Keyword.put_new(:now, nil)
      |> Keyword.put_new(:provider_gate_fun, &SystemState.provider_calls_allowed/0)

    state = Map.new(merged)

    valid? =
      valid_schedule?(state) and valid_reconcile_limits?(state) and valid_callbacks?(state) and
        valid_test_now?(state[:now])

    if valid?, do: {:ok, state}, else: {:error, :invalid_pull_request_poller_options}
  end

  defp integer_between?(value, minimum, maximum),
    do: is_integer(value) and value >= minimum and value <= maximum

  defp valid_schedule?(state) do
    integer_between?(state[:poll_interval_ms], 1_000, 3_600_000) and
      integer_between?(state[:initial_delay_ms], 0, 300_000)
  end

  defp valid_reconcile_limits?(state) do
    integer_between?(state[:batch_size], 1, 50) and
      integer_between?(state[:claim_seconds], 1, 600) and
      integer_between?(state[:reconcile_seconds], 1, 3_600)
  end

  defp valid_callbacks?(state) do
    is_function(state[:client_fun], 0) and is_function(state[:token_fun], 3) and
      is_function(state[:status_fun], 7) and is_function(state[:provider_gate_fun], 0)
  end

  defp valid_test_now?(nil), do: true
  defp valid_test_now?(%DateTime{}), do: true
  defp valid_test_now?(_now), do: false

  defp normalize_error({:github_status, _status, _redacted}), do: :github_status_error

  defp normalize_error(reason)
       when reason in [
              :github_request_failed,
              :invalid_github_response,
              :invalid_github_pull_request_response,
              :github_pull_request_identity_mismatch,
              :invalid_github_pull_request_url,
              :invalid_github_check_runs_response,
              :invalid_github_commit_status_response,
              :invalid_github_pull_request_reviews_response,
              :github_repository_scope_mismatch,
              :github_permission_scope_mismatch,
              :invalid_github_installation_token_response,
              :invalid_github_tracking_token,
              :missing_github_app_id,
              :missing_github_app_private_key,
              :invalid_github_installation_id
            ],
       do: reason

  defp normalize_error(_reason), do: :github_reconcile_failed

  defp error_code(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp error_code({reason, _detail}) when is_atom(reason), do: Atom.to_string(reason)
  defp error_code(_reason), do: "pull_request_reconcile_failed"
end
