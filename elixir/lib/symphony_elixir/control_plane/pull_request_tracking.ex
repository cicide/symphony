defmodule SymphonyElixir.ControlPlane.PullRequestTracking do
  @moduledoc """
  PostgreSQL ownership and reconciliation transitions for bounded GitHub pull
  request projections.

  External GitHub calls are deliberately kept out of these transactions.
  """

  import Ecto.Query

  alias SymphonyElixir.ControlPlane.Job
  alias SymphonyElixir.ControlPlane.OutboxEvent
  alias SymphonyElixir.ControlPlane.PullRequestProjection
  alias SymphonyElixir.ControlPlane.SystemState
  alias SymphonyElixir.GitHubApp.Client.PullRequestSnapshot
  alias SymphonyElixir.Integrations
  alias SymphonyElixir.Repo

  @maximum_batch_size 50
  @maximum_claim_seconds 600
  @maximum_reconcile_seconds 3_600
  @maximum_backoff_seconds 900

  @doc """
  Persists the validated response from draft-PR creation. The caller must invoke
  this from the same transaction that completes the owning outbox event.
  """
  @spec persist_created!(Job.t(), PullRequestSnapshot.t()) ::
          PullRequestProjection.t() | no_return()
  def persist_created!(%Job{repository: repository} = job, %PullRequestSnapshot{} = snapshot)
      when not is_nil(repository) do
    ensure_created_identity!(job, repository, snapshot)

    projection =
      Repo.one(
        from(projection in PullRequestProjection,
          where: projection.job_id == ^job.id,
          lock: "FOR UPDATE"
        )
      )

    if projection, do: ensure_immutable_identity!(projection, snapshot)
    now = SystemState.transaction_timestamp!()

    attrs = %{
      job_id: job.id,
      repository_id: repository.id,
      number: snapshot.number,
      url: snapshot.url,
      head_branch: snapshot.head_branch,
      head_sha: snapshot.head_sha,
      base_branch: snapshot.base_branch,
      draft: snapshot.draft,
      state: snapshot.state,
      check_state: :unknown,
      review_state: :unknown,
      check_run_count: 0,
      status_context_count: 0,
      review_count: 0,
      last_reconciled_at: nil,
      last_reconcile_error: nil,
      next_reconcile_at: now,
      reconcile_attempt_count: 0
    }

    changeset = PullRequestProjection.changeset(projection || %PullRequestProjection{}, attrs)

    case if(projection, do: Repo.update(changeset), else: Repo.insert(changeset)) do
      {:ok, persisted} -> persisted
      {:error, changeset} -> Repo.rollback(changeset)
    end
  end

  @doc false
  @spec persist_created!(Job.t(), PullRequestSnapshot.t(), DateTime.t()) ::
          PullRequestProjection.t() | no_return()
  def persist_created!(%Job{} = job, %PullRequestSnapshot{} = snapshot, %DateTime{}) do
    # Compatibility for existing in-transaction callers. The supplied value is
    # deliberately ignored so projection scheduling can never trust app time.
    persist_created!(job, snapshot)
  end

  @doc """
  Claims at most `limit` due, non-terminal projections before network I/O by
  moving their next eligible time forward for a bounded claim window.
  """
  @spec claim_due(DateTime.t() | nil, pos_integer(), pos_integer()) ::
          {:ok, [PullRequestProjection.t()]} | {:error, term()}
  def claim_due(test_now, limit, claim_seconds)
      when (is_nil(test_now) or is_struct(test_now, DateTime)) and is_integer(limit) and
             limit in 1..@maximum_batch_size and
             is_integer(claim_seconds) and claim_seconds in 1..@maximum_claim_seconds do
    Repo.transaction(fn ->
      now = SystemState.transaction_timestamp!(test_now)

      due =
        PullRequestProjection
        |> where(
          [projection],
          projection.state in [:open, :unknown] and projection.next_reconcile_at <= ^now
        )
        |> order_by([projection], asc: projection.next_reconcile_at, asc: projection.inserted_at)
        |> limit(^limit)
        |> lock("FOR UPDATE SKIP LOCKED")
        |> Repo.all()

      claimed_until = DateTime.add(now, claim_seconds, :second)

      Enum.map(due, fn projection ->
        projection
        |> PullRequestProjection.changeset(%{next_reconcile_at: claimed_until})
        |> Repo.update!()
      end)
    end)
  end

  def claim_due(_now, _limit, _claim_seconds), do: {:error, :invalid_pull_request_claim_options}

  @doc """
  Records one validated GitHub snapshot and creates an idempotent Slack outbox
  event only when checks newly become all-success or terminally fail.
  """
  @spec record_success(
          Ecto.UUID.t(),
          PullRequestSnapshot.t(),
          DateTime.t() | nil,
          pos_integer()
        ) ::
          {:ok, PullRequestProjection.t()} | {:error, term()}
  def record_success(projection_id, %PullRequestSnapshot{} = snapshot, test_now, interval_seconds)
      when (is_nil(test_now) or is_struct(test_now, DateTime)) and
             is_integer(interval_seconds) and interval_seconds in 1..@maximum_reconcile_seconds do
    transaction(fn ->
      projection = fetch_projection_for_update!(projection_id)
      ensure_reconciled_identity!(projection, snapshot)
      now = SystemState.transaction_timestamp!(test_now)

      previous_head_sha = projection.head_sha
      previous_check_state = projection.check_state

      updated =
        projection
        |> PullRequestProjection.changeset(%{
          head_sha: snapshot.head_sha,
          draft: snapshot.draft,
          state: snapshot.state,
          check_state: snapshot.check_state,
          review_state: snapshot.review_state,
          check_run_count: snapshot.check_run_count,
          status_context_count: snapshot.status_context_count,
          review_count: snapshot.review_count,
          last_reconciled_at: now,
          last_reconcile_error: nil,
          next_reconcile_at: DateTime.add(now, interval_seconds, :second),
          reconcile_attempt_count: 0
        })
        |> update_or_rollback!()

      maybe_insert_check_transition!(
        updated,
        previous_head_sha,
        previous_check_state
      )

      updated
    end)
  end

  def record_success(_projection_id, _snapshot, _now, _interval_seconds),
    do: {:error, :invalid_pull_request_reconcile_options}

  @doc """
  Stores only a fixed error code after a failed reconcile and schedules bounded
  exponential backoff. Arbitrary response bodies are never accepted here.
  """
  @spec record_error(Ecto.UUID.t(), atom(), DateTime.t() | nil) ::
          {:ok, PullRequestProjection.t()} | {:error, term()}
  def record_error(projection_id, error_code, test_now)
      when is_atom(error_code) and (is_nil(test_now) or is_struct(test_now, DateTime)) do
    transaction(fn ->
      projection = fetch_projection_for_update!(projection_id)
      now = SystemState.transaction_timestamp!(test_now)
      attempts = min(projection.reconcile_attempt_count + 1, 30)
      exponent = min(attempts - 1, 4)
      delay_seconds = min(60 * round(:math.pow(2, exponent)), @maximum_backoff_seconds)

      projection
      |> PullRequestProjection.changeset(%{
        last_reconciled_at: now,
        last_reconcile_error: error_code |> Atom.to_string() |> String.slice(0, 100),
        next_reconcile_at: DateTime.add(now, delay_seconds, :second),
        reconcile_attempt_count: attempts
      })
      |> update_or_rollback!()
    end)
  end

  def record_error(_projection_id, _error_code, _now),
    do: {:error, :invalid_pull_request_reconcile_error}

  defp ensure_created_identity!(job, repository, snapshot) do
    valid? =
      job.kind == :agent and job.status == :succeeded and job.repository_id == repository.id and
        repository.provider == :github and
        repository.github_repository_id == snapshot.repository_id and
        same_repository?(repository.full_name, snapshot.repository_full_name) and snapshot.draft and
        snapshot.state == :open

    unless valid?, do: Repo.rollback(:github_pull_request_identity_mismatch)
  end

  defp ensure_immutable_identity!(projection, snapshot) do
    valid? =
      projection.number == snapshot.number and projection.url == snapshot.url and
        projection.head_branch == snapshot.head_branch and
        projection.base_branch == snapshot.base_branch

    unless valid?, do: Repo.rollback(:github_pull_request_identity_mismatch)
  end

  defp ensure_reconciled_identity!(projection, snapshot) do
    projection = Repo.preload(projection, :repository)

    valid? =
      projection.number == snapshot.number and projection.url == snapshot.url and
        projection.head_branch == snapshot.head_branch and
        projection.base_branch == snapshot.base_branch and
        projection.repository.github_repository_id == snapshot.repository_id and
        same_repository?(projection.repository.full_name, snapshot.repository_full_name)

    unless valid?, do: Repo.rollback(:github_pull_request_identity_mismatch)
  end

  defp fetch_projection_for_update!(projection_id) do
    Repo.one(
      from(projection in PullRequestProjection,
        where: projection.id == ^projection_id,
        lock: "FOR UPDATE"
      )
    ) || Repo.rollback(:pull_request_projection_not_found)
  end

  defp update_or_rollback!(changeset) do
    case Repo.update(changeset) do
      {:ok, record} -> record
      {:error, changeset} -> Repo.rollback(changeset)
    end
  end

  defp maybe_insert_check_transition!(
         %PullRequestProjection{check_state: state} = projection,
         previous_head_sha,
         previous_state
       )
       when state in [:success, :failure] do
    if previous_head_sha != projection.head_sha or previous_state != state do
      projection = Repo.preload(projection, job: :work_item)
      event_name = if state == :success, do: "succeeded", else: "failed"

      attrs = %{
        aggregate_type: "pull_request_projection",
        aggregate_id: projection.id,
        topic: "integration.slack",
        event_type: "slack.pr_checks_#{event_name}",
        idempotency_key: "pull_request:#{projection.id}:head:#{projection.head_sha}:checks:#{state}",
        payload:
          without_nil_values(%{
            "notification_type" => "pr_checks_#{event_name}",
            "title" => work_item_title(projection.job),
            "summary" => check_summary(state),
            "dashboard_url" => Integrations.dashboard_url("control-plane"),
            "resource_url" => projection.url
          })
      }

      %OutboxEvent{}
      |> OutboxEvent.changeset(attrs)
      |> Repo.insert!(on_conflict: :nothing, conflict_target: :idempotency_key)
    end

    :ok
  end

  defp maybe_insert_check_transition!(
         %PullRequestProjection{},
         _previous_head_sha,
         _previous_state
       ),
       do: :ok

  defp check_summary(:success), do: "All observed checks and commit statuses succeeded"
  defp check_summary(:failure), do: "A check run or commit status failed"

  defp work_item_title(%{work_item: %{identifier: identifier, title: title}}),
    do: "#{identifier}: #{title}"

  defp work_item_title(_job), do: "Symphony pull request"

  defp same_repository?(left, right) when is_binary(left) and is_binary(right),
    do: String.downcase(left) == String.downcase(right)

  defp same_repository?(_left, _right), do: false

  defp without_nil_values(map), do: Map.reject(map, fn {_key, value} -> is_nil(value) end)

  defp transaction(fun) do
    case Repo.transaction(fun) do
      {:ok, value} -> {:ok, value}
      {:error, reason} -> {:error, reason}
    end
  end
end
