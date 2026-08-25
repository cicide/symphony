defmodule SymphonyElixir.ControlPlane.ManualCoordination do
  @moduledoc """
  Fail-closed reservation and handoff workflow for authenticated Codex App users.

  Callers must pass the authenticated operator identity supplied by the
  coordinator's operator-auth layer. GitHub identities and pull-request text are
  always read from the persisted reservation; no public operation accepts a
  repository, branch, URL, API path, or pull-request body.

  GitHub and PostgreSQL cannot participate in one atomic transaction. The
  service fences competing coordinator transitions and verifies the remote head
  both before and after draft-PR reconciliation (and twice before release), but
  an external principal could still push after the final remote read. Operator
  UI must require the manual Codex session to be stopped before release/cancel;
  later pull-request polling remains the durable detector for subsequent pushes.
  """

  import Ecto.Query

  alias SymphonyElixir.ControlPlane.AuditEvent
  alias SymphonyElixir.ControlPlane.CoordinationContext
  alias SymphonyElixir.ControlPlane.Job
  alias SymphonyElixir.ControlPlane.ManualGitHub
  alias SymphonyElixir.ControlPlane.ManualHandoff
  alias SymphonyElixir.ControlPlane.ManualReservation
  alias SymphonyElixir.ControlPlane.Message
  alias SymphonyElixir.ControlPlane.OutboxEvent
  alias SymphonyElixir.ControlPlane.PullRequestTracking
  alias SymphonyElixir.ControlPlane.Repository
  alias SymphonyElixir.ControlPlane.SystemState
  alias SymphonyElixir.GitHubApp.Client.PullRequestSnapshot
  alias SymphonyElixir.Integrations
  alias SymphonyElixir.Repo

  @default_reservation_seconds 14_400
  @expiration_batch_limit 100
  @minimum_reservation_seconds 60
  @maximum_reservation_seconds 86_400
  @safe_operator ~r/\A[A-Za-z0-9][A-Za-z0-9@._:+\/-]{0,127}\z/
  @safe_branch ~r/\Acodex\/[A-Za-z0-9][A-Za-z0-9._\/-]{0,199}\z/
  @safe_ref ~r/\A[A-Za-z0-9][A-Za-z0-9._\/-]{0,199}\z/
  @safe_sha ~r/\A(?:[a-f0-9]{40}|[a-f0-9]{64})\z/
  @type persistence_error :: Ecto.Changeset.t() | atom() | term()
  @type pull_request_result :: %{
          number: pos_integer(),
          url: String.t(),
          head_branch: String.t(),
          head_sha: String.t(),
          base_branch: String.t(),
          draft: true
        }
  @type completion_result :: %{
          reservation: ManualReservation.t(),
          job: Job.t(),
          message: Message.t(),
          pull_request: pull_request_result()
        }
  @type release_result :: %{reservation: ManualReservation.t(), job: Job.t()}

  @doc """
  Atomically reserves one ready, unprotected, queued agent job for an operator.

  `opts` accepts `:reservation_seconds`. The `:now` override exists only for
  deterministic tests and is rejected by production builds.
  """
  @spec reserve_job(Ecto.UUID.t(), String.t(), keyword()) ::
          {:ok, ManualReservation.t()} | {:error, persistence_error()}
  def reserve_job(job_id, operator, opts \\ []) when is_list(opts) do
    with {:ok, operator} <- validate_operator(operator),
         {:ok, test_now} <- now_option(opts),
         {:ok, reservation_seconds} <- reservation_seconds_option(opts) do
      transaction(fn ->
        reserve_job_in_transaction(job_id, operator, test_now, reservation_seconds)
      end)
    end
  end

  @doc """
  Reads one reservation only when it belongs to the authenticated operator.
  """
  @spec get_reservation(Ecto.UUID.t(), String.t()) ::
          {:ok, ManualReservation.t()}
          | {:error, :invalid_operator | :reservation_not_found | :reservation_operator_mismatch}
  def get_reservation(reservation_id, operator) do
    with {:ok, operator} <- validate_operator(operator) do
      case Repo.get(ManualReservation, reservation_id) do
        %ManualReservation{operator: ^operator} = reservation ->
          {:ok, Repo.preload(reservation, [:repository, :message, job: :work_item])}

        %ManualReservation{} ->
          {:error, :reservation_operator_mismatch}

        nil ->
          {:error, :reservation_not_found}
      end
    end
  end

  @doc """
  Validates a manual handoff, verifies its exact remote branch commit, and
  reconciles one deterministic draft pull request before committing completion.

  `github_client` is the coordinator-owned GitHub App client. Tests may set
  `opts[:github_adapter]` to a module implementing `ManualGitHub`'s behavior.
  """
  @spec submit_handoff(Ecto.UUID.t(), String.t(), map(), term(), keyword()) ::
          {:ok, completion_result()} | {:error, persistence_error()}
  def submit_handoff(reservation_id, operator, attrs, github_client, opts \\ [])
      when is_list(opts) do
    with {:ok, operator} <- validate_operator(operator),
         {:ok, handoff} <- ManualHandoff.validate(attrs),
         {:ok, _test_now} <- now_option(opts),
         {:ok, adapter} <- github_adapter_option(opts) do
      handoff_digest = ManualHandoff.digest(handoff)

      case begin_submission(reservation_id, operator, handoff, handoff_digest, opts) do
        {:ok, {:already_completed, reservation}} ->
          completed_result(reservation)

        {:ok, {:reconcile, reservation}} ->
          reconcile_submission(
            reservation,
            operator,
            handoff,
            handoff_digest,
            github_client,
            adapter,
            opts
          )

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  @doc """
  Explicitly adopts an elapsed reservation and immediately runs the same exact
  branch/draft-PR reconciliation as `submit_handoff/5` with a fresh expiry.

  This is the recovery path for an honest manual session that pushed work after
  its reservation elapsed. A pending ambiguous handoff can be adopted only with
  the exact same bounded handoff digest and commit.
  """
  @spec adopt_expired_handoff(Ecto.UUID.t(), String.t(), map(), term(), keyword()) ::
          {:ok, completion_result()} | {:error, persistence_error()}
  def adopt_expired_handoff(reservation_id, operator, attrs, github_client, opts \\ [])
      when is_list(opts) do
    with {:ok, operator} <- validate_operator(operator),
         {:ok, handoff} <- ManualHandoff.validate(attrs),
         {:ok, test_now} <- now_option(opts),
         {:ok, reservation_seconds} <- reservation_seconds_option(opts),
         {:ok, _adapter} <- github_adapter_option(opts),
         handoff_digest = ManualHandoff.digest(handoff),
         :ok <-
           adopt_expired_in_transaction(
             reservation_id,
             operator,
             handoff_digest,
             handoff["commit"],
             test_now,
             reservation_seconds
           ) do
      submit_handoff(reservation_id, operator, handoff, github_client, opts)
    end
  end

  @doc """
  Safely returns a reserved job to the automated queue only after GitHub proves
  the assigned branch is absent or still exactly at its trusted base commit.
  """
  @spec release_reservation(Ecto.UUID.t(), String.t(), term(), keyword()) ::
          {:ok, release_result()} | {:error, persistence_error()}
  def release_reservation(reservation_id, operator, github_client, opts \\ [])
      when is_list(opts) do
    safely_finish_reservation(reservation_id, operator, :release, github_client, opts)
  end

  @doc """
  Safely cancels a reserved job only after the same no-side-effect GitHub proof
  required by `release_reservation/4`.
  """
  @spec cancel_reservation(Ecto.UUID.t(), String.t(), term(), keyword()) ::
          {:ok, release_result()} | {:error, persistence_error()}
  def cancel_reservation(reservation_id, operator, github_client, opts \\ [])
      when is_list(opts) do
    safely_finish_reservation(reservation_id, operator, :cancel, github_client, opts)
  end

  @doc """
  Marks elapsed reservations expired without ever changing their jobs back to
  queued. Release or cancel still requires a subsequent remote-branch proof.
  """
  @spec expire_stale_reservations() ::
          {:ok, non_neg_integer()} | {:error, persistence_error()}
  def expire_stale_reservations, do: expire_stale_reservations_with_time(nil)

  @spec expire_stale_reservations(DateTime.t()) ::
          {:ok, non_neg_integer()} | {:error, persistence_error()}
  def expire_stale_reservations(%DateTime{} = test_now) do
    expire_stale_reservations_with_time(test_now)
  end

  def expire_stale_reservations(_now), do: {:error, :invalid_reservation_time}

  defp expire_stale_reservations_with_time(test_now) do
    transaction(fn ->
      now = SystemState.transaction_timestamp!(test_now)

      reservations =
        Repo.all(
          from(reservation in ManualReservation,
            where:
              reservation.status in [:active, :reconciling, :reconciliation_required] and
                reservation.expires_at <= ^now,
            order_by: [asc: reservation.expires_at, asc: reservation.inserted_at, asc: reservation.id],
            limit: @expiration_batch_limit,
            lock: "FOR UPDATE SKIP LOCKED"
          )
        )

      Enum.each(reservations, fn reservation ->
        expire_locked_reservation!(reservation)

        insert_audit!(%{
          actor: "coordinator",
          action: "manual_reservation.expired",
          target_type: "manual_reservation",
          target_id: reservation.id,
          metadata: %{"job_id" => reservation.job_id}
        })
      end)

      length(reservations)
    end)
  end

  defp reserve_job_in_transaction(job_id, operator, test_now, reservation_seconds) do
    job = fetch_job_for_update!(job_id) |> Repo.preload([:repository, :work_item])
    now = SystemState.transaction_timestamp!(test_now)
    ensure_reservable!(job, now)
    snapshot = job_snapshot!(job)
    attempt_number = next_manual_attempt_number(job.id)

    coordination_context_manifest =
      case CoordinationContext.manual_manifest(job.id, now) do
        {:ok, manifest} -> manifest
        {:error, reason} -> Repo.rollback(reason)
      end

    reservation =
      %ManualReservation{}
      |> ManualReservation.changeset(
        Map.merge(snapshot, %{
          job_id: job.id,
          repository_id: job.repository.id,
          attempt_number: attempt_number,
          operator: operator,
          status: :active,
          job_input_digest: job.approval_input_digest,
          expires_at: DateTime.add(now, reservation_seconds, :second),
          coordination_context_manifest: coordination_context_manifest
        })
      )
      |> insert_or_rollback!()

    job
    |> Job.changeset(%{status: :reserved, last_error: nil})
    |> update_or_rollback!()

    insert_audit!(%{
      actor: operator,
      action: "manual_reservation.created",
      target_type: "manual_reservation",
      target_id: reservation.id,
      metadata: %{
        "attempt_number" => attempt_number,
        "job_id" => job.id,
        "repository_id" => job.repository.id
      }
    })

    insert_outbox!(%{
      aggregate_type: "manual_reservation",
      aggregate_id: reservation.id,
      topic: "control_plane.manual",
      event_type: "manual_reservation.created",
      idempotency_key: "manual_reservation:#{reservation.id}:created",
      payload: %{"job_id" => job.id, "operator" => operator}
    })

    Repo.preload(reservation, [:repository, job: :work_item])
  end

  defp adopt_expired_in_transaction(
         reservation_id,
         operator,
         handoff_digest,
         commit_sha,
         test_now,
         reservation_seconds
       ) do
    context = %{
      operator: operator,
      handoff_digest: handoff_digest,
      commit_sha: commit_sha,
      test_now: test_now,
      reservation_seconds: reservation_seconds
    }

    case transaction(fn -> adopt_expired_in_transaction!(reservation_id, context) end) do
      {:ok, :ok} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp adopt_expired_in_transaction!(reservation_id, context) do
    {reservation, job} = locked_reservation_and_job!(reservation_id)
    ensure_reservation_identity!(reservation, job, context.operator)
    now = SystemState.transaction_timestamp!(context.test_now)

    cond do
      not expired?(reservation, now) ->
        Repo.rollback(:reservation_not_expired)

      reservation.status not in [:active, :reconciling, :reconciliation_required, :expired] ->
        Repo.rollback(:reservation_not_adoptable)

      true ->
        adopt_expired_reservation!(reservation, job, context, now)
    end
  end

  defp adopt_expired_reservation!(reservation, job, context, now) do
    ensure_pending_handoff_matches!(
      reservation,
      context.handoff_digest,
      context.commit_sha
    )

    new_expires_at = DateTime.add(now, context.reservation_seconds, :second)

    reservation
    |> ManualReservation.changeset(%{
      status: :active,
      expires_at: new_expires_at,
      last_error_code: nil,
      release_action: nil
    })
    |> update_or_rollback!()

    insert_audit!(%{
      actor: context.operator,
      action: "manual_reservation.adopted",
      target_type: "manual_reservation",
      target_id: reservation.id,
      metadata: %{"job_id" => job.id, "handoff_digest" => context.handoff_digest}
    })

    insert_outbox!(%{
      aggregate_type: "manual_reservation",
      aggregate_id: reservation.id,
      topic: "control_plane.manual",
      event_type: "manual_reservation.adopted",
      idempotency_key: adopted_event_key(reservation.id, new_expires_at),
      payload: %{"job_id" => job.id}
    })

    :ok
  end

  defp adopted_event_key(reservation_id, expires_at) do
    timestamp = DateTime.to_unix(expires_at, :microsecond)
    "manual_reservation:#{reservation_id}:adopted:#{timestamp}"
  end

  defp ensure_reservable!(job, now) do
    cond do
      not reservable_job_type_and_status?(job) ->
        Repo.rollback(:job_not_reservable)

      job_already_assigned?(job) ->
        Repo.rollback(:job_not_reservable)

      DateTime.compare(job.available_at, now) == :gt ->
        Repo.rollback(:job_not_available)

      job.attempt_count >= job.max_attempts ->
        Repo.rollback(:job_attempts_exhausted)

      blocking_dependency?(job.id) ->
        Repo.rollback(:job_dependencies_incomplete)

      true ->
        :ok
    end
  end

  defp reservable_job_type_and_status?(job) do
    job.kind == :agent and job.status == :queued and is_nil(job.approval_action)
  end

  defp job_already_assigned?(job) do
    not is_nil(job.assigned_worker_id) or not is_nil(job.lease_owner)
  end

  defp blocking_dependency?(job_id) do
    Repo.exists?(
      from(dependency in SymphonyElixir.ControlPlane.JobDependency,
        join: prerequisite in Job,
        on: prerequisite.id == dependency.depends_on_job_id,
        where: dependency.job_id == ^job_id and prerequisite.status != :succeeded
      )
    )
  end

  defp job_snapshot!(%Job{repository: %Repository{} = repository} = job) do
    payload = job.payload
    pull_request = map_value(payload, "pull_request")

    snapshot = %{
      branch: map_value(payload, "branch"),
      base_sha: map_value(payload, "baseSha"),
      title: map_value(pull_request, "title"),
      body: map_value(pull_request, "body"),
      routed_repository: payload |> map_value("routing", %{}) |> map_value("repository")
    }

    if valid_job_snapshot?(repository, snapshot) do
      %{
        repository_full_name: repository.full_name,
        github_repository_id: repository.github_repository_id,
        base_branch: repository.default_branch,
        base_sha: String.downcase(snapshot.base_sha),
        branch: snapshot.branch,
        pull_request_title: String.trim(snapshot.title),
        pull_request_body: String.trim(snapshot.body)
      }
    else
      Repo.rollback(:invalid_job_handoff_payload)
    end
  end

  defp job_snapshot!(_job), do: Repo.rollback(:invalid_job_handoff_payload)

  defp valid_job_snapshot?(repository, snapshot) do
    valid_snapshot_repository?(repository) and valid_snapshot_refs?(repository, snapshot) and
      bounded_nonblank?(snapshot.title, 256) and bounded_nonblank?(snapshot.body, 8_000) and
      valid_snapshot_route?(repository, snapshot.routed_repository)
  end

  defp valid_snapshot_repository?(repository) do
    repository.provider == :github and is_integer(repository.github_repository_id) and
      repository.github_repository_id > 0
  end

  defp valid_snapshot_refs?(repository, snapshot) do
    is_binary(snapshot.branch) and Regex.match?(@safe_branch, snapshot.branch) and
      is_binary(snapshot.base_sha) and
      Regex.match?(@safe_sha, String.downcase(snapshot.base_sha)) and
      is_binary(repository.default_branch) and
      Regex.match?(@safe_ref, repository.default_branch)
  end

  defp valid_snapshot_route?(_repository, nil), do: true

  defp valid_snapshot_route?(repository, routed_repository),
    do: same_repository?(routed_repository, repository.full_name)

  defp next_manual_attempt_number(job_id) do
    from(reservation in ManualReservation,
      where: reservation.job_id == ^job_id,
      select: coalesce(max(reservation.attempt_number), 0)
    )
    |> Repo.one()
    |> Kernel.+(1)
  end

  defp begin_submission(reservation_id, operator, handoff, handoff_digest, opts) do
    transaction(fn ->
      begin_submission_in_transaction(reservation_id, operator, handoff, handoff_digest, opts)
    end)
    |> normalize_expiration_error()
  end

  defp begin_submission_in_transaction(reservation_id, operator, handoff, handoff_digest, opts) do
    {reservation, job} = locked_reservation_and_job!(reservation_id)
    ensure_reservation_identity!(reservation, job, operator)
    now = transaction_time(opts)
    commit_sha = handoff["commit"]

    cond do
      reservation.status == :completed ->
        completed_submission!(reservation, handoff_digest, commit_sha)

      reservation.status in [:released, :canceled] ->
        Repo.rollback(:reservation_terminal)

      reservation.status == :expired or expired?(reservation, now) ->
        expired = expire_locked_reservation!(reservation)
        {:error, {:reservation_expired, expired.id}}

      reservation.status == :release_verifying ->
        Repo.rollback(:reservation_release_in_progress)

      reservation.status in [:active, :reconciling, :reconciliation_required] ->
        begin_reconciliation!(reservation, handoff_digest, commit_sha)
    end
  end

  defp completed_submission!(reservation, handoff_digest, commit_sha) do
    if exact_handoff?(reservation, handoff_digest, commit_sha),
      do: {:already_completed, reservation},
      else: Repo.rollback(:handoff_conflict)
  end

  defp begin_reconciliation!(reservation, handoff_digest, commit_sha) do
    ensure_pending_handoff_matches!(reservation, handoff_digest, commit_sha)

    reconciling =
      reservation
      |> ManualReservation.changeset(%{
        status: :reconciling,
        handoff: %{},
        handoff_digest: handoff_digest,
        submitted_commit_sha: commit_sha,
        last_error_code: nil,
        release_action: nil
      })
      |> update_or_rollback!()

    {:reconcile, Repo.preload(reconciling, [:repository, job: :work_item])}
  end

  defp reconcile_submission(
         reservation,
         operator,
         handoff,
         handoff_digest,
         github_client,
         adapter,
         opts
       ) do
    commit_sha = handoff["commit"]

    case safe_branch_head(adapter, github_client, reservation) do
      {:ok, {:present, ^commit_sha}} ->
        reconcile_pull_request(
          reservation,
          operator,
          handoff,
          handoff_digest,
          github_client,
          adapter,
          opts
        )

      {:ok, :absent} ->
        submission_failure(
          reservation,
          operator,
          handoff_digest,
          "github_branch_missing",
          true,
          opts
        )

      {:ok, {:present, _other_sha}} ->
        submission_failure(
          reservation,
          operator,
          handoff_digest,
          "github_branch_head_mismatch",
          true,
          opts
        )

      {:error, reason} ->
        submission_failure(
          reservation,
          operator,
          handoff_digest,
          github_error_code(reason),
          true,
          opts
        )
    end
  end

  defp reconcile_pull_request(
         reservation,
         operator,
         handoff,
         handoff_digest,
         github_client,
         adapter,
         opts
       ) do
    commit_sha = handoff["commit"]

    case safe_reconcile(adapter, github_client, reservation, commit_sha) do
      {:ok, %PullRequestSnapshot{} = snapshot} ->
        cond do
          not valid_snapshot?(reservation, snapshot, commit_sha) ->
            submission_failure(
              reservation,
              operator,
              handoff_digest,
              "github_pull_request_identity_mismatch",
              false,
              opts
            )

          is_integer(handoff["pullRequestNumber"]) and
              handoff["pullRequestNumber"] != snapshot.number ->
            submission_failure(
              reservation,
              operator,
              handoff_digest,
              "github_pull_request_reference_mismatch",
              true,
              opts
            )

          true ->
            confirm_reconciled_submission(
              reservation,
              operator,
              handoff,
              handoff_digest,
              snapshot,
              github_client,
              adapter,
              opts
            )
        end

      {:ok, _invalid_snapshot} ->
        submission_failure(
          reservation,
          operator,
          handoff_digest,
          "github_pull_request_identity_mismatch",
          false,
          opts
        )

      {:error, reason} ->
        submission_failure(
          reservation,
          operator,
          handoff_digest,
          github_error_code(reason),
          false,
          opts
        )
    end
  end

  defp confirm_reconciled_submission(
         reservation,
         operator,
         handoff,
         handoff_digest,
         snapshot,
         github_client,
         adapter,
         opts
       ) do
    case safe_branch_head(adapter, github_client, reservation) do
      {:ok, {:present, head_sha}} when head_sha == snapshot.head_sha ->
        finalize_submission(
          reservation.id,
          operator,
          handoff,
          handoff_digest,
          snapshot,
          opts
        )

      {:ok, _changed_or_absent} ->
        submission_failure(
          reservation,
          operator,
          handoff_digest,
          "github_branch_changed_after_reconciliation",
          false,
          opts
        )

      {:error, reason} ->
        submission_failure(
          reservation,
          operator,
          handoff_digest,
          github_error_code(reason),
          false,
          opts
        )
    end
  end

  defp finalize_submission(reservation_id, operator, handoff, handoff_digest, snapshot, opts) do
    transaction(fn ->
      {reservation, job} = locked_reservation_and_job!(reservation_id)
      ensure_reservation_identity!(reservation, job, operator)
      now = transaction_time(opts)

      cond do
        reservation.status == :completed and
            exact_handoff?(reservation, handoff_digest, snapshot.head_sha) ->
          {:already_completed, reservation}

        reservation.status not in [:reconciling, :reconciliation_required] ->
          Repo.rollback(:reservation_not_reconciling)

        reservation.handoff_digest != handoff_digest or
            reservation.submitted_commit_sha != snapshot.head_sha ->
          Repo.rollback(:handoff_conflict)

        expired?(reservation, now) ->
          reservation
          |> ManualReservation.changeset(%{
            status: :reconciliation_required,
            last_error_code: "reservation_expired_during_reconciliation"
          })
          |> update_or_rollback!()

          {:error, :reservation_expired_during_reconciliation}

        not valid_snapshot?(reservation, snapshot, reservation.submitted_commit_sha) ->
          Repo.rollback(:github_pull_request_identity_mismatch)

        true ->
          completed_job =
            job
            |> Job.changeset(%{status: :succeeded, completed_at: now, last_error: nil})
            |> update_or_rollback!()
            |> Repo.preload([:repository, :work_item])

          message = insert_completion_message!(reservation, completed_job, handoff, snapshot)

          completed_reservation =
            reservation
            |> ManualReservation.changeset(%{
              status: :completed,
              handoff: handoff,
              message_id: message.id,
              pull_request_number: snapshot.number,
              pull_request_url: snapshot.url,
              completed_at: now,
              last_error_code: nil,
              release_action: nil
            })
            |> update_or_rollback!()

          PullRequestTracking.persist_created!(completed_job, snapshot, now)
          insert_completion_evidence!(completed_reservation, completed_job, message, snapshot, operator)

          %{
            reservation: Repo.preload(completed_reservation, [:repository, :message]),
            job: completed_job,
            message: message,
            pull_request: pull_request_result(snapshot)
          }
      end
    end)
    |> normalize_finalization_result()
  end

  defp insert_completion_message!(reservation, job, handoff, snapshot) do
    %Message{}
    |> Message.changeset(%{
      job_id: job.id,
      sender: reservation.operator,
      recipient: "next-agent",
      kind: :status,
      body: "Manual Codex App handoff completed",
      payload: %{
        "manual_reservation_id" => reservation.id,
        "manual_attempt_number" => reservation.attempt_number,
        "handoff" => handoff,
        "commit" => reservation.submitted_commit_sha,
        "pull_request" => %{"number" => snapshot.number, "url" => snapshot.url}
      }
    })
    |> insert_or_rollback!()
  end

  defp insert_completion_evidence!(reservation, job, message, snapshot, operator) do
    insert_audit!(%{
      actor: operator,
      action: "manual_reservation.completed",
      target_type: "manual_reservation",
      target_id: reservation.id,
      metadata: %{
        "job_id" => job.id,
        "message_id" => message.id,
        "pull_request_number" => snapshot.number,
        "submitted_commit_sha" => snapshot.head_sha
      }
    })

    insert_outbox!(%{
      aggregate_type: "manual_reservation",
      aggregate_id: reservation.id,
      topic: "control_plane.manual",
      event_type: "manual_handoff.completed",
      idempotency_key: "manual_reservation:#{reservation.id}:completed",
      payload: %{
        "job_id" => job.id,
        "message_id" => message.id,
        "pull_request_number" => snapshot.number
      }
    })

    insert_outbox!(%{
      aggregate_type: "message",
      aggregate_id: message.id,
      topic: "coordination.messages",
      event_type: "message.created",
      idempotency_key: "message:#{message.id}:created",
      payload: %{
        "job_id" => job.id,
        "recipient" => message.recipient,
        "kind" => message.kind
      }
    })

    insert_outbox!(%{
      aggregate_type: "manual_reservation",
      aggregate_id: reservation.id,
      topic: "integration.slack",
      event_type: "slack.draft_pr_ready",
      idempotency_key: "manual_reservation:#{reservation.id}:slack:draft_pr_ready",
      payload:
        without_nil_values(%{
          "notification_type" => "draft_pr_ready",
          "title" => work_item_title(job),
          "summary" => "Manual Codex App handoff is ready for owner review",
          "dashboard_url" => Integrations.dashboard_url("control-plane"),
          "resource_url" => snapshot.url
        })
    })

    insert_outbox!(%{
      aggregate_type: "manual_reservation",
      aggregate_id: reservation.id,
      topic: "integration.linear",
      event_type: "linear.comment",
      idempotency_key: "manual_reservation:#{reservation.id}:linear:completed",
      payload: %{
        "issue_id" => job.work_item.external_id,
        "body" => "Symphony received a manual Codex App handoff: #{snapshot.url}"
      }
    })
  end

  defp submission_failure(
         reservation,
         operator,
         handoff_digest,
         error_code,
         clear_pending,
         opts
       ) do
    case record_submission_failure(
           reservation.id,
           operator,
           handoff_digest,
           error_code,
           clear_pending,
           opts
         ) do
      {:ok, %ManualReservation{status: :completed} = completed} -> completed_result(completed)
      {:ok, _reservation} -> {:error, fixed_error_atom(error_code)}
      {:error, reason} -> {:error, reason}
    end
  end

  defp record_submission_failure(
         reservation_id,
         operator,
         handoff_digest,
         error_code,
         clear_pending,
         opts
       ) do
    context = %{
      operator: operator,
      handoff_digest: handoff_digest,
      error_code: error_code,
      clear_pending: clear_pending,
      opts: opts
    }

    transaction(fn -> record_submission_failure_in_transaction(reservation_id, context) end)
  end

  defp record_submission_failure_in_transaction(reservation_id, context) do
    {reservation, job} = locked_reservation_and_job!(reservation_id)
    ensure_reservation_identity!(reservation, job, context.operator)
    _now = transaction_time(context.opts)

    cond do
      reservation.status == :completed ->
        reservation

      reservation.status not in [:reconciling, :reconciliation_required] ->
        Repo.rollback(:reservation_not_reconciling)

      reservation.handoff_digest != context.handoff_digest ->
        Repo.rollback(:handoff_conflict)

      true ->
        transition_submission_failure!(reservation, context)
    end
  end

  defp transition_submission_failure!(reservation, context) do
    attrs = submission_failure_attrs(context.error_code, context.clear_pending)

    reservation
    |> ManualReservation.changeset(attrs)
    |> update_or_rollback!()
  end

  defp submission_failure_attrs(error_code, false) do
    %{
      status: :reconciliation_required,
      last_error_code: error_code,
      release_action: nil
    }
  end

  defp submission_failure_attrs(error_code, true) do
    error_code
    |> submission_failure_attrs(false)
    |> Map.merge(%{handoff: %{}, handoff_digest: nil, submitted_commit_sha: nil})
  end

  defp safely_finish_reservation(reservation_id, operator, action, github_client, opts) do
    with {:ok, operator} <- validate_operator(operator),
         {:ok, _test_now} <- now_option(opts),
         {:ok, adapter} <- github_adapter_option(opts),
         {:ok, disposition} <- begin_safe_finish(reservation_id, operator, action, opts) do
      finish_reservation_disposition(
        disposition,
        operator,
        action,
        github_client,
        adapter,
        opts
      )
    end
  end

  defp finish_reservation_disposition(
         {:already_finished, result},
         _operator,
         _action,
         _github_client,
         _adapter,
         _opts
       ),
       do: {:ok, result}

  defp finish_reservation_disposition(
         {:verify, reservation},
         operator,
         action,
         github_client,
         adapter,
         opts
       ) do
    adapter
    |> safe_branch_head(github_client, reservation)
    |> continue_safe_finish(reservation, operator, action, github_client, adapter, opts)
  end

  defp continue_safe_finish(
         {:ok, state},
         reservation,
         operator,
         action,
         github_client,
         adapter,
         opts
       ) do
    if safe_release_state?(state, reservation) do
      confirm_safe_finish(reservation, operator, action, github_client, adapter, opts)
    else
      safe_finish_failure(reservation.id, operator, "remote_branch_has_changes", opts)
    end
  end

  defp continue_safe_finish(
         {:error, reason},
         reservation,
         operator,
         _action,
         _github_client,
         _adapter,
         opts
       ) do
    safe_finish_failure(reservation.id, operator, github_error_code(reason), opts)
  end

  defp confirm_safe_finish(reservation, operator, action, github_client, adapter, opts) do
    case safe_branch_head(adapter, github_client, reservation) do
      {:ok, state} ->
        if safe_release_state?(state, reservation) do
          finalize_safe_finish(reservation.id, operator, action, opts)
        else
          safe_finish_failure(
            reservation.id,
            operator,
            "remote_branch_changed_during_release",
            opts
          )
        end

      {:error, reason} ->
        safe_finish_failure(reservation.id, operator, github_error_code(reason), opts)
    end
  end

  defp safe_release_state?(:absent, _reservation), do: true

  defp safe_release_state?({:present, sha}, reservation),
    do: sha == reservation.base_sha

  defp begin_safe_finish(reservation_id, operator, action, opts) do
    transaction(fn ->
      begin_safe_finish_in_transaction(reservation_id, operator, action, opts)
    end)
  end

  defp begin_safe_finish_in_transaction(reservation_id, operator, action, opts) do
    {reservation, job} = locked_reservation_and_job!(reservation_id)
    ensure_reservation_identity!(reservation, job, operator)
    _now = transaction_time(opts)

    cond do
      reservation_already_finished?(reservation, action) ->
        {:already_finished, %{reservation: reservation, job: job}}

      reservation.status in [:completed, :released, :canceled] ->
        Repo.rollback(:reservation_terminal)

      release_action_conflict?(reservation, action) ->
        Repo.rollback(:reservation_release_conflict)

      reservation.status == :reconciling ->
        Repo.rollback(:reservation_reconciliation_in_progress)

      reservation.status in [
        :active,
        :reconciliation_required,
        :release_verifying,
        :expired
      ] ->
        begin_release_verification!(reservation, action)
    end
  end

  defp reservation_already_finished?(reservation, action) do
    (reservation.status == :released and action == :release) or
      (reservation.status == :canceled and action == :cancel)
  end

  defp release_action_conflict?(reservation, action) do
    reservation.status == :release_verifying and reservation.release_action != action
  end

  defp begin_release_verification!(reservation, action) do
    verifying =
      reservation
      |> ManualReservation.changeset(%{
        status: :release_verifying,
        release_action: action,
        last_error_code: nil
      })
      |> update_or_rollback!()
      |> Repo.preload([:repository, job: :work_item])

    {:verify, verifying}
  end

  defp finalize_safe_finish(reservation_id, operator, action, opts) do
    transaction(fn ->
      {reservation, job} = locked_reservation_and_job!(reservation_id)
      ensure_reservation_identity!(reservation, job, operator)

      cond do
        reservation.status == :released and action == :release ->
          %{reservation: reservation, job: job}

        reservation.status == :canceled and action == :cancel ->
          %{reservation: reservation, job: job}

        reservation.status != :release_verifying or reservation.release_action != action ->
          Repo.rollback(:reservation_release_conflict)

        true ->
          now = transaction_time(opts)
          {reservation_status, job_status, timestamp_field, event_suffix} = release_transition(action)

          released_job =
            job
            |> Job.changeset(%{
              status: job_status,
              completed_at: if(job_status == :canceled, do: now, else: nil),
              last_error: nil
            })
            |> update_or_rollback!()

          released_reservation =
            reservation
            |> ManualReservation.changeset(
              Map.put(
                %{
                  status: reservation_status,
                  last_error_code: nil,
                  release_action: action
                },
                timestamp_field,
                now
              )
            )
            |> update_or_rollback!()

          insert_audit!(%{
            actor: operator,
            action: "manual_reservation.#{event_suffix}",
            target_type: "manual_reservation",
            target_id: reservation.id,
            metadata: %{"job_id" => job.id}
          })

          insert_outbox!(%{
            aggregate_type: "manual_reservation",
            aggregate_id: reservation.id,
            topic: "control_plane.manual",
            event_type: "manual_reservation.#{event_suffix}",
            idempotency_key: "manual_reservation:#{reservation.id}:#{event_suffix}",
            payload: %{"job_id" => job.id}
          })

          %{reservation: released_reservation, job: released_job}
      end
    end)
  end

  defp safe_finish_failure(reservation_id, operator, error_code, opts) do
    case transaction(fn ->
           safe_finish_failure_in_transaction(reservation_id, operator, error_code, opts)
         end) do
      {:ok, _reservation} -> {:error, fixed_error_atom(error_code)}
      {:error, reason} -> {:error, reason}
    end
  end

  defp safe_finish_failure_in_transaction(reservation_id, operator, error_code, opts) do
    {reservation, job} = locked_reservation_and_job!(reservation_id)
    ensure_reservation_identity!(reservation, job, operator)
    _now = transaction_time(opts)
    transition_safe_finish_failure!(reservation, error_code)
  end

  defp transition_safe_finish_failure!(
         %ManualReservation{status: :release_verifying} = reservation,
         error_code
       ) do
    reservation
    |> ManualReservation.changeset(%{
      status: :reconciliation_required,
      last_error_code: error_code,
      release_action: nil
    })
    |> update_or_rollback!()
  end

  defp transition_safe_finish_failure!(reservation, _error_code), do: reservation

  defp locked_reservation_and_job!(reservation_id) do
    reservation =
      Repo.one(
        from(reservation in ManualReservation,
          where: reservation.id == ^reservation_id,
          lock: "FOR UPDATE"
        )
      ) || Repo.rollback(:reservation_not_found)

    job = fetch_job_for_update!(reservation.job_id) |> Repo.preload([:repository, :work_item])
    {Repo.preload(reservation, [:repository, :message]), job}
  end

  defp ensure_reservation_identity!(reservation, job, operator) do
    cond do
      reservation.operator != operator ->
        Repo.rollback(:reservation_operator_mismatch)

      not same_job_identity?(reservation, job) ->
        Repo.rollback(:reservation_job_identity_mismatch)

      not same_repository_identity?(reservation, job) ->
        Repo.rollback(:reservation_repository_identity_mismatch)

      not expected_job_status?(reservation, job) ->
        Repo.rollback(:reservation_job_status_mismatch)

      true ->
        :ok
    end
  end

  defp same_job_identity?(reservation, job) do
    job.id == reservation.job_id and job.repository_id == reservation.repository_id and
      job.approval_input_digest == reservation.job_input_digest and job.kind == :agent and
      is_nil(job.approval_action)
  end

  defp same_repository_identity?(reservation, job) do
    match?(%Repository{}, job.repository) and
      job.repository.github_repository_id == reservation.github_repository_id and
      same_repository?(job.repository.full_name, reservation.repository_full_name) and
      job.repository.default_branch == reservation.base_branch
  end

  defp expected_job_status?(%ManualReservation{status: :completed}, job),
    do: job.status == :succeeded

  defp expected_job_status?(%ManualReservation{status: :released}, job),
    do: job.status == :queued

  defp expected_job_status?(%ManualReservation{status: :canceled}, job),
    do: job.status == :canceled

  defp expected_job_status?(_reservation, job), do: job.status == :reserved

  defp ensure_pending_handoff_matches!(%ManualReservation{handoff_digest: nil}, _digest, _commit),
    do: :ok

  defp ensure_pending_handoff_matches!(reservation, digest, commit) do
    if exact_handoff?(reservation, digest, commit),
      do: :ok,
      else: Repo.rollback(:handoff_reconciliation_conflict)
  end

  defp exact_handoff?(reservation, digest, commit) do
    reservation.handoff_digest == digest and reservation.submitted_commit_sha == commit
  end

  defp expire_locked_reservation!(reservation) do
    {status, error_code} =
      if is_binary(reservation.handoff_digest) do
        {:reconciliation_required, "reservation_expired_during_reconciliation"}
      else
        {:expired, "reservation_expired"}
      end

    reservation
    |> ManualReservation.changeset(%{status: status, last_error_code: error_code})
    |> update_or_rollback!()
  end

  defp valid_snapshot?(reservation, snapshot, commit_sha) do
    valid_snapshot_repository_identity?(reservation, snapshot) and
      valid_snapshot_pull_request?(reservation, snapshot) and
      valid_snapshot_commit?(snapshot, commit_sha)
  end

  defp valid_snapshot_repository_identity?(reservation, snapshot) do
    snapshot.repository_id == reservation.github_repository_id and
      same_repository?(snapshot.repository_full_name, reservation.repository_full_name)
  end

  defp valid_snapshot_pull_request?(reservation, snapshot) do
    is_integer(snapshot.number) and snapshot.number > 0 and snapshot.draft == true and
      snapshot.state == :open and snapshot.head_branch == reservation.branch and
      snapshot.base_branch == reservation.base_branch and
      valid_pull_request_url?(snapshot.url, reservation.repository_full_name, snapshot.number)
  end

  defp valid_snapshot_commit?(snapshot, commit_sha), do: snapshot.head_sha == commit_sha

  defp valid_pull_request_url?(url, repository_full_name, number) when is_binary(url) do
    String.downcase(url) ==
      String.downcase("https://github.com/#{repository_full_name}/pull/#{number}")
  end

  defp valid_pull_request_url?(_url, _repository_full_name, _number), do: false

  defp safe_branch_head(adapter, github_client, reservation) do
    case adapter.branch_head(github_client, reservation) do
      {:ok, :absent} ->
        {:ok, :absent}

      {:ok, {:present, sha}} when is_binary(sha) ->
        sha = String.downcase(sha)

        if Regex.match?(@safe_sha, sha),
          do: {:ok, {:present, sha}},
          else: {:error, :invalid_github_reference_response}

      {:error, reason} ->
        {:error, reason}

      _other ->
        {:error, :invalid_github_reference_response}
    end
  rescue
    _error -> {:error, :github_request_failed}
  catch
    _kind, _reason -> {:error, :github_request_failed}
  end

  defp safe_reconcile(adapter, github_client, reservation, commit_sha) do
    case adapter.reconcile_draft_pull_request(github_client, reservation, commit_sha) do
      {:ok, snapshot} -> {:ok, snapshot}
      {:error, reason} -> {:error, reason}
      _other -> {:error, :invalid_github_pull_request_response}
    end
  rescue
    _error -> {:error, :github_request_failed}
  catch
    _kind, _reason -> {:error, :github_request_failed}
  end

  defp completed_result(reservation) do
    reservation = Repo.preload(reservation, [:message, :repository, job: :work_item], force: true)

    case reservation do
      %ManualReservation{status: :completed, message: %Message{}, job: %Job{} = job} ->
        {:ok,
         %{
           reservation: reservation,
           job: job,
           message: reservation.message,
           pull_request: pull_request_result(reservation)
         }}

      _reservation ->
        {:error, :incomplete_manual_handoff}
    end
  end

  defp pull_request_result(%PullRequestSnapshot{} = snapshot) do
    %{
      number: snapshot.number,
      url: snapshot.url,
      head_branch: snapshot.head_branch,
      head_sha: snapshot.head_sha,
      base_branch: snapshot.base_branch,
      draft: true
    }
  end

  defp pull_request_result(%ManualReservation{} = reservation) do
    %{
      number: reservation.pull_request_number,
      url: reservation.pull_request_url,
      head_branch: reservation.branch,
      head_sha: reservation.submitted_commit_sha,
      base_branch: reservation.base_branch,
      draft: true
    }
  end

  defp normalize_expiration_error({:error, {:reservation_expired, _reservation_id}}),
    do: {:error, :reservation_expired}

  defp normalize_expiration_error(result), do: result

  defp normalize_finalization_result({:ok, {:already_completed, reservation}}),
    do: completed_result(reservation)

  defp normalize_finalization_result(result), do: result

  defp github_error_code(reason) do
    case error_atom(reason) do
      :ambiguous_github_pull_request_response -> "ambiguous_github_pull_request_response"
      :github_pull_request_identity_mismatch -> "github_pull_request_identity_mismatch"
      :github_repository_scope_mismatch -> "github_repository_scope_mismatch"
      :invalid_github_pull_request_response -> "invalid_github_pull_request_response"
      :invalid_github_pull_request_url -> "invalid_github_pull_request_url"
      :invalid_github_reference_response -> "invalid_github_reference_response"
      :pull_request_is_not_draft -> "pull_request_is_not_draft"
      _reason -> "github_unavailable"
    end
  end

  defp error_atom(value) when is_atom(value), do: value
  defp error_atom({value, _detail}) when is_atom(value), do: value
  defp error_atom(_value), do: :github_unavailable

  defp fixed_error_atom("ambiguous_github_pull_request_response"),
    do: :ambiguous_github_pull_request_response

  defp fixed_error_atom("github_branch_head_mismatch"), do: :github_branch_head_mismatch
  defp fixed_error_atom("github_branch_missing"), do: :github_branch_missing

  defp fixed_error_atom("github_branch_changed_after_reconciliation"),
    do: :github_branch_changed_after_reconciliation

  defp fixed_error_atom("github_pull_request_identity_mismatch"),
    do: :github_pull_request_identity_mismatch

  defp fixed_error_atom("github_pull_request_reference_mismatch"),
    do: :github_pull_request_reference_mismatch

  defp fixed_error_atom("github_repository_scope_mismatch"),
    do: :github_repository_scope_mismatch

  defp fixed_error_atom("invalid_github_pull_request_response"),
    do: :invalid_github_pull_request_response

  defp fixed_error_atom("invalid_github_pull_request_url"),
    do: :invalid_github_pull_request_url

  defp fixed_error_atom("invalid_github_reference_response"),
    do: :invalid_github_reference_response

  defp fixed_error_atom("pull_request_is_not_draft"), do: :pull_request_is_not_draft
  defp fixed_error_atom("remote_branch_has_changes"), do: :remote_branch_has_changes

  defp fixed_error_atom("remote_branch_changed_during_release"),
    do: :remote_branch_changed_during_release

  defp fixed_error_atom(_error_code), do: :github_unavailable

  defp release_transition(:release), do: {:released, :queued, :released_at, "released"}
  defp release_transition(:cancel), do: {:canceled, :canceled, :canceled_at, "canceled"}

  defp validate_operator(operator) when is_binary(operator) do
    operator = String.trim(operator)

    if Regex.match?(@safe_operator, operator),
      do: {:ok, operator},
      else: {:error, :invalid_operator}
  end

  defp validate_operator(_operator), do: {:error, :invalid_operator}

  defp reservation_seconds_option(opts) do
    case Keyword.get(opts, :reservation_seconds, @default_reservation_seconds) do
      seconds
      when is_integer(seconds) and seconds >= @minimum_reservation_seconds and
             seconds <= @maximum_reservation_seconds ->
        {:ok, seconds}

      _seconds ->
        {:error, :invalid_reservation_seconds}
    end
  end

  defp now_option(opts) do
    case Keyword.get(opts, :now) do
      nil -> {:ok, nil}
      %DateTime{} = now -> {:ok, now}
      _now -> {:error, :invalid_reservation_time}
    end
  end

  defp transaction_time(opts),
    do: SystemState.transaction_timestamp!(Keyword.get(opts, :now))

  defp github_adapter_option(opts) do
    adapter = Keyword.get(opts, :github_adapter, ManualGitHub)

    if is_atom(adapter) and function_exported?(adapter, :branch_head, 2) and
         function_exported?(adapter, :reconcile_draft_pull_request, 3) do
      {:ok, adapter}
    else
      {:error, :invalid_github_adapter}
    end
  end

  defp expired?(reservation, now),
    do: DateTime.compare(reservation.expires_at, now) in [:lt, :eq]

  defp bounded_nonblank?(value, maximum_bytes) when is_binary(value) do
    trimmed = String.trim(value)

    trimmed != "" and String.valid?(trimmed) and not String.contains?(trimmed, <<0>>) and
      byte_size(trimmed) <= maximum_bytes
  end

  defp bounded_nonblank?(_value, _maximum_bytes), do: false

  defp same_repository?(left, right) when is_binary(left) and is_binary(right),
    do: String.downcase(left) == String.downcase(right)

  defp same_repository?(_left, _right), do: false

  defp work_item_title(%Job{work_item: %{identifier: identifier, title: title}}),
    do: "#{identifier}: #{title}"

  defp work_item_title(_job), do: "Symphony manual handoff"

  defp map_value(map, key, default \\ nil)

  defp map_value(map, key, default) when is_map(map) do
    Map.get(map, key, default)
  end

  defp map_value(_map, _key, default), do: default

  defp fetch_job_for_update!(job_id) do
    Repo.one(from(job in Job, where: job.id == ^job_id, lock: "FOR UPDATE")) ||
      Repo.rollback(:job_not_found)
  end

  defp insert_audit!(attrs) do
    %AuditEvent{}
    |> AuditEvent.changeset(attrs)
    |> insert_or_rollback!()
  end

  defp insert_outbox!(attrs) do
    %OutboxEvent{}
    |> OutboxEvent.changeset(attrs)
    |> insert_or_rollback!()
  end

  defp insert_or_rollback!(changeset) do
    case Repo.insert(changeset) do
      {:ok, record} -> record
      {:error, changeset} -> Repo.rollback(changeset)
    end
  end

  defp update_or_rollback!(changeset) do
    case Repo.update(changeset) do
      {:ok, record} -> record
      {:error, changeset} -> Repo.rollback(changeset)
    end
  end

  defp transaction(fun) do
    case Repo.transaction(fun) do
      {:ok, {:error, reason}} -> {:error, reason}
      {:ok, result} -> {:ok, result}
      {:error, reason} -> {:error, reason}
    end
  end

  defp without_nil_values(map), do: Map.reject(map, fn {_key, value} -> is_nil(value) end)
end
