defmodule SymphonyElixir.ControlPlane do
  @moduledoc """
  Transactional API for Symphony's durable PostgreSQL control plane.

  Workers claim only ordinary `:agent` jobs through row locks and renewable,
  fenced leases. Generic protected approvals are durable records, but they do
  not make merge, deploy, destructive, or secret-change jobs executable through
  the version 1 worker claim path.
  """

  import Ecto.Query

  alias Ecto.Adapters.SQL
  alias SymphonyElixir.ControlPlane.ApprovalPolicy
  alias SymphonyElixir.ControlPlane.ApprovalRequest
  alias SymphonyElixir.ControlPlane.AuditEvent
  alias SymphonyElixir.ControlPlane.CoordinationContext
  alias SymphonyElixir.ControlPlane.Digest
  alias SymphonyElixir.ControlPlane.Job
  alias SymphonyElixir.ControlPlane.JobDependency
  alias SymphonyElixir.ControlPlane.Message
  alias SymphonyElixir.ControlPlane.OutboxEvent
  alias SymphonyElixir.ControlPlane.Project
  alias SymphonyElixir.ControlPlane.Repository
  alias SymphonyElixir.ControlPlane.RepositoryCredentialRateLimit
  alias SymphonyElixir.ControlPlane.Run
  alias SymphonyElixir.ControlPlane.RunEvent
  alias SymphonyElixir.ControlPlane.SecretGuard
  alias SymphonyElixir.ControlPlane.SystemState
  alias SymphonyElixir.ControlPlane.Worker
  alias SymphonyElixir.ControlPlane.WorkerCredential
  alias SymphonyElixir.ControlPlane.WorkerRepositoryScope
  alias SymphonyElixir.ControlPlane.WorkItem
  alias SymphonyElixir.Repo

  @default_lease_seconds 300
  @default_repository_credential_max_issuances 4
  @default_repository_credential_window_seconds 3_600
  @maximum_repository_credential_max_issuances 20
  @maximum_repository_credential_window_seconds 86_400
  @minimum_repository_credential_window_seconds 60
  @default_approval_ttl_seconds 900
  @maximum_approval_ttl_seconds 3_600
  @maximum_coordination_messages 100
  @job_dependency_graph_advisory_lock 5_999_169_731_003_993_689
  @maximum_operator_message_bytes 4_000
  @worker_message_kinds [:coordination, :status, :question, :answer]
  @worker_visible_message_recipients ["all", "next-agent", "worker"]
  @terminal_outcomes [:succeeded, :failed, :canceled]
  @redacted_completion_error "worker_reported_error_redacted"

  @type persistence_error :: Ecto.Changeset.t() | atom() | term()
  @type claim :: %{
          job: Job.t(),
          run: Run.t(),
          lease_token: String.t(),
          fencing_token: non_neg_integer()
        }

  @spec create_project(map()) :: {:ok, Project.t()} | {:error, Ecto.Changeset.t()}
  def create_project(attrs), do: Repo.insert(Project.changeset(%Project{}, attrs))

  @spec create_repository(map()) :: {:ok, Repository.t()} | {:error, Ecto.Changeset.t()}
  def create_repository(attrs), do: Repo.insert(Repository.changeset(%Repository{}, attrs))

  @spec create_work_item(map()) :: {:ok, WorkItem.t()} | {:error, Ecto.Changeset.t()}
  def create_work_item(attrs), do: Repo.insert(WorkItem.changeset(%WorkItem{}, attrs))

  @spec register_worker(map()) :: {:ok, Worker.t()} | {:error, persistence_error()}
  def register_worker(attrs) do
    with {:ok, repository_ids} <-
           WorkerRepositoryScope.normalize_repository_ids(attr(attrs, :repository_ids, [])) do
      transaction(fn ->
        system_fencing_epoch = SystemState.lock_current_epoch!()

        worker =
          %Worker{}
          |> Worker.changeset(attrs)
          |> Ecto.Changeset.put_change(:system_fencing_epoch, system_fencing_epoch)
          |> insert_or_rollback()

        WorkerRepositoryScope.insert_all!(worker.id, repository_ids)
        worker
      end)
    end
  end

  @spec update_worker_registration(Ecto.UUID.t(), pos_integer(), map()) ::
          {:ok, Worker.t()} | {:error, persistence_error()}
  def update_worker_registration(worker_id, credential_generation, attrs) do
    transaction(fn ->
      worker = fetch_authenticated_worker_for_update(worker_id, credential_generation)
      now = SystemState.transaction_timestamp!()
      ensure_registration_matches_provisioning!(worker, attrs)

      metadata =
        Map.merge(worker.metadata, %{
          "architecture" => attr(attrs, :architecture),
          "protocol_version" => attr(attrs, :protocol_version),
          "worker_version" => attr(attrs, :version)
        })

      worker
      |> Worker.changeset(%{
        status: :online,
        last_heartbeat_at: now,
        registered_credential_generation: credential_generation,
        metadata: metadata
      })
      |> insert_or_update_or_rollback()
    end)
  end

  @spec heartbeat_worker(Ecto.UUID.t(), pos_integer()) ::
          {:ok, Worker.t()} | {:error, persistence_error()}
  def heartbeat_worker(worker_id, credential_generation) do
    transaction(fn ->
      worker = fetch_authenticated_worker_for_update(worker_id, credential_generation)
      ensure_current_registration!(worker)
      now = SystemState.transaction_timestamp!()

      worker
      |> Worker.changeset(%{status: :online, last_heartbeat_at: now})
      |> insert_or_update_or_rollback()
    end)
  end

  @doc """
  Immediately rejects the current worker bearer, drains the worker, and fences
  every active run. This is an explicit owner operation, never a scheduler path.
  """
  @spec revoke_worker_credential(Ecto.UUID.t(), String.t()) ::
          {:ok, %{worker: Worker.t(), fenced_jobs: non_neg_integer()}}
          | {:error, persistence_error()}
  def revoke_worker_credential(worker_id, actor) do
    with {:ok, worker_id} <- cast_uuid(worker_id, :invalid_worker_id),
         {:ok, actor} <- credential_lifecycle_actor(actor) do
      transaction(fn -> revoke_worker_credential_in_transaction(worker_id, actor) end)
    end
  end

  defp revoke_worker_credential_in_transaction(worker_id, actor) do
    worker = fetch_worker_for_update(worker_id)

    if worker.revoked_at do
      Repo.rollback(:worker_credential_already_revoked)
    end

    now = SystemState.transaction_timestamp!()
    generation = worker.credential_generation + 1
    fenced_jobs = fence_worker_jobs!(worker.id, generation, now)

    revoked =
      worker
      |> Worker.changeset(%{
        status: :unhealthy,
        draining: true,
        revoked_at: now,
        credential_generation: generation,
        fencing_generation: worker.fencing_generation + 1
      })
      |> insert_or_update_or_rollback()

    insert_audit!(%{
      actor: actor,
      action: "worker.credential_revoked",
      target_type: "worker",
      target_id: worker.id,
      metadata: %{
        "credential_generation" => generation,
        "fenced_jobs" => fenced_jobs
      }
    })

    %{worker: revoked, fenced_jobs: fenced_jobs}
  end

  @doc """
  Replaces a worker bearer and returns the new value exactly once. The worker
  remains drained and offline until the owner updates the machine secret and
  explicitly resumes it.
  """
  @spec rotate_worker_credential(Ecto.UUID.t(), String.t()) ::
          {:ok, %{worker: Worker.t(), credential: String.t(), fenced_jobs: non_neg_integer()}}
          | {:error, persistence_error()}
  def rotate_worker_credential(worker_id, actor) do
    with {:ok, worker_id} <- cast_uuid(worker_id, :invalid_worker_id),
         {:ok, actor} <- credential_lifecycle_actor(actor) do
      credential = WorkerCredential.generate()

      transaction(fn ->
        worker = fetch_worker_for_update(worker_id)
        system_fencing_epoch = SystemState.lock_current_epoch!()
        now = SystemState.transaction_timestamp!()
        generation = worker.credential_generation + 1
        fenced_jobs = fence_worker_jobs!(worker.id, generation, now)

        rotated =
          worker
          |> Worker.changeset(%{
            credential: credential,
            credential_generation: generation,
            revoked_at: nil,
            status: :offline,
            draining: true,
            fencing_generation: worker.fencing_generation + 1,
            system_fencing_epoch: system_fencing_epoch
          })
          |> insert_or_update_or_rollback()

        insert_audit!(%{
          actor: actor,
          action: "worker.credential_rotated",
          target_type: "worker",
          target_id: worker.id,
          metadata: %{
            "credential_generation" => generation,
            "fenced_jobs" => fenced_jobs
          }
        })

        %{worker: rotated, credential: credential, fenced_jobs: fenced_jobs}
      end)
    end
  end

  @spec set_worker_draining(Ecto.UUID.t(), boolean(), String.t()) ::
          {:ok, Worker.t()} | {:error, persistence_error()}
  def set_worker_draining(worker_id, draining, actor) when is_boolean(draining) do
    with {:ok, worker_id} <- cast_uuid(worker_id, :invalid_worker_id),
         {:ok, actor} <- credential_lifecycle_actor(actor) do
      transaction(fn -> set_worker_draining_in_transaction(worker_id, draining, actor) end)
    end
  end

  def set_worker_draining(_worker_id, _draining, _actor), do: {:error, :invalid_draining_state}

  defp set_worker_draining_in_transaction(worker_id, draining, actor) do
    worker = fetch_worker_for_update(worker_id)
    ensure_worker_can_resume!(worker, draining)

    updated =
      worker
      |> Worker.changeset(%{draining: draining})
      |> insert_or_update_or_rollback()

    insert_audit!(%{
      actor: actor,
      action: if(draining, do: "worker.draining_enabled", else: "worker.draining_disabled"),
      target_type: "worker",
      target_id: worker.id,
      metadata: %{}
    })

    updated
  end

  defp ensure_worker_can_resume!(_worker, true), do: :ok

  defp ensure_worker_can_resume!(worker, false) do
    system_fencing_epoch = SystemState.lock_worker_epoch!()

    if worker.system_fencing_epoch != system_fencing_epoch,
      do: Repo.rollback(:worker_credential_stale)

    if worker.revoked_at, do: Repo.rollback(:worker_credential_revoked)

    if worker.status != :online or
         worker.registered_credential_generation != worker.credential_generation,
       do: Repo.rollback(:worker_registration_required)
  end

  @spec authenticate_worker(String.t()) ::
          {:ok, Worker.t()} | {:error, :invalid_credential | :unavailable}
  def authenticate_worker(credential)
      when is_binary(credential) and byte_size(credential) >= 32 do
    credential_digest = Digest.secret_digest(credential)

    case Repo.one(
           from(worker in Worker,
             where: worker.credential_digest == ^credential_digest and is_nil(worker.revoked_at)
           )
         ) do
      %Worker{} = worker -> authenticate_worker_epoch(worker)
      nil -> {:error, :invalid_credential}
    end
  rescue
    _error in [DBConnection.ConnectionError, Postgrex.Error] -> {:error, :unavailable}
  end

  def authenticate_worker(_credential), do: {:error, :invalid_credential}

  defp authenticate_worker_epoch(worker) do
    case SystemState.worker_credential_allowed(worker.system_fencing_epoch) do
      :ok -> {:ok, worker}
      {:error, :system_fencing_epoch_stale} -> {:error, :invalid_credential}
      {:error, _reason} -> {:error, :unavailable}
    end
  end

  @spec add_dependency(map()) :: {:ok, JobDependency.t()} | {:error, persistence_error()}
  def add_dependency(attrs), do: add_dependency(attrs, "system:control-plane")

  @spec add_dependency(map(), String.t()) ::
          {:ok, JobDependency.t()} | {:error, persistence_error()}
  def add_dependency(attrs, actor) do
    with {:ok, actor} <- credential_lifecycle_actor(actor) do
      transaction(fn -> add_dependency_in_transaction(attrs, actor) end)
    end
  end

  @spec create_message(map()) :: {:ok, Message.t()} | {:error, persistence_error()}
  def create_message(attrs) do
    transaction(fn ->
      message = insert_or_rollback(Message.changeset(%Message{}, attrs))
      insert_message_evidence!(message)
      message
    end)
  end

  @doc """
  Appends an idempotent, server-authenticated operator message for the next
  automated turn. The client message identifier binds retries to the exact job,
  operator, and body.
  """
  @spec create_operator_coordination_message(
          Ecto.UUID.t(),
          String.t(),
          Ecto.UUID.t(),
          String.t()
        ) :: {:ok, Message.t()} | {:error, persistence_error()}
  def create_operator_coordination_message(job_id, operator, client_message_id, body) do
    with {:ok, job_id} <- cast_uuid(job_id, :invalid_job_identifier),
         {:ok, client_message_id} <-
           cast_uuid(client_message_id, :invalid_message_identifier),
         {:ok, operator} <- credential_lifecycle_actor(operator),
         {:ok, body} <- operator_message_body(body) do
      attrs = %{
        job_id: job_id,
        sender: operator,
        recipient: "next-agent",
        kind: :coordination,
        body: body,
        payload: %{},
        client_message_id: client_message_id
      }

      persist_operator_coordination_message(job_id, client_message_id, attrs)
    end
  end

  @doc """
  Idempotently marks one operator-targeted message read from the authenticated
  dashboard and records the server-derived operator identity in the audit log.
  """
  @spec acknowledge_operator_message(Ecto.UUID.t(), String.t()) ::
          {:ok, Message.t()} | {:error, persistence_error()}
  def acknowledge_operator_message(message_id, operator) do
    with {:ok, message_id} <- cast_uuid(message_id, :invalid_message_identifier),
         {:ok, operator} <- credential_lifecycle_actor(operator) do
      transaction(fn -> acknowledge_operator_message_in_transaction(message_id, operator) end)
    end
  end

  @doc """
  Returns bounded, credential-free coordination context for the current fenced
  run. Context includes the job itself and direct prerequisite jobs only.
  """
  @spec list_coordination_messages(
          Ecto.UUID.t(),
          Ecto.UUID.t(),
          pos_integer(),
          String.t(),
          non_neg_integer()
        ) ::
          {:ok,
           %{
             messages: [Message.t()],
             next_after_message_id: Ecto.UUID.t() | nil,
             context: map()
           }}
          | {:error, persistence_error()}
  def list_coordination_messages(
        run_id,
        worker_id,
        credential_generation,
        lease_token,
        fencing_token
      ) do
    list_coordination_messages(
      run_id,
      worker_id,
      credential_generation,
      lease_token,
      fencing_token,
      []
    )
  end

  @spec list_coordination_messages(
          Ecto.UUID.t(),
          Ecto.UUID.t(),
          pos_integer(),
          String.t(),
          non_neg_integer(),
          keyword()
        ) ::
          {:ok,
           %{
             messages: [Message.t()],
             next_after_message_id: Ecto.UUID.t() | nil,
             context: map()
           }}
          | {:error, persistence_error()}
  def list_coordination_messages(
        run_id,
        worker_id,
        credential_generation,
        lease_token,
        fencing_token,
        opts
      )
      when is_list(opts) do
    with {:ok, limit} <- coordination_limit_option(opts),
         {:ok, after_message_id} <- coordination_after_option(opts),
         {:ok, test_now} <- optional_datetime_option(opts, :now) do
      transaction(fn ->
        list_coordination_messages_in_transaction(
          run_id,
          worker_id,
          credential_generation,
          lease_token,
          fencing_token,
          %{limit: limit, after_message_id: after_message_id, test_now: test_now}
        )
      end)
    end
  end

  def list_coordination_messages(
        _run_id,
        _worker_id,
        _credential_generation,
        _lease_token,
        _fencing_token,
        _opts
      ),
      do: {:error, :invalid_coordination_options}

  @doc """
  Appends an idempotent worker-to-operator coordination message. Worker, run,
  job, sender, and recipient identities are derived from the current fence.
  """
  @spec append_worker_coordination_message(
          Ecto.UUID.t(),
          Ecto.UUID.t(),
          pos_integer(),
          String.t(),
          non_neg_integer(),
          map()
        ) :: {:ok, Message.t()} | {:error, persistence_error()}
  def append_worker_coordination_message(
        run_id,
        worker_id,
        credential_generation,
        lease_token,
        fencing_token,
        attrs
      )
      when is_map(attrs) do
    with {:ok, body} <- worker_message_body(attr(attrs, :body)),
         {:ok, kind} <- worker_message_kind(attr(attrs, :kind)),
         {:ok, recipient} <- worker_message_recipient(attr(attrs, :recipient, "operator")),
         {:ok, client_message_id} <- worker_message_id(attr(attrs, :client_message_id)) do
      transaction(fn ->
        append_worker_coordination_message_in_transaction(
          run_id,
          worker_id,
          credential_generation,
          lease_token,
          fencing_token,
          %{
            body: body,
            kind: kind,
            recipient: recipient,
            client_message_id: client_message_id
          }
        )
      end)
    end
  end

  def append_worker_coordination_message(
        _run_id,
        _worker_id,
        _credential_generation,
        _lease_token,
        _fencing_token,
        _attrs
      ),
      do: {:error, :invalid_coordination_message}

  @doc """
  Marks only messages visible to the current fenced job context as read.
  """
  @spec acknowledge_coordination_messages(
          Ecto.UUID.t(),
          Ecto.UUID.t(),
          pos_integer(),
          String.t(),
          non_neg_integer(),
          [Ecto.UUID.t()]
        ) :: {:ok, non_neg_integer()} | {:error, persistence_error()}
  def acknowledge_coordination_messages(
        run_id,
        worker_id,
        credential_generation,
        lease_token,
        fencing_token,
        message_ids
      )
      when is_list(message_ids) and length(message_ids) <= @maximum_coordination_messages do
    with {:ok, message_ids} <- cast_unique_uuids(message_ids) do
      transaction(fn ->
        acknowledge_coordination_messages_in_transaction(
          run_id,
          worker_id,
          credential_generation,
          lease_token,
          fencing_token,
          message_ids
        )
      end)
    end
  end

  def acknowledge_coordination_messages(
        _run_id,
        _worker_id,
        _credential_generation,
        _lease_token,
        _fencing_token,
        _message_ids
      ),
      do: {:error, :invalid_coordination_message_ids}

  @spec enqueue_job(map()) :: {:ok, Job.t()} | {:error, persistence_error()}
  def enqueue_job(attrs) do
    actor = attr(attrs, :actor, "system")

    transaction(fn ->
      attrs =
        attrs
        |> bind_job_project!()
        |> put_default_attr(:available_at, SystemState.transaction_timestamp!())

      job = insert_or_rollback(Job.changeset(%Job{}, attrs))

      insert_audit!(%{
        actor: actor,
        action: "job.enqueued",
        target_type: "job",
        target_id: job.id,
        metadata: %{"kind" => job.kind, "approval_action" => job.approval_action}
      })

      insert_outbox!(%{
        aggregate_type: "job",
        aggregate_id: job.id,
        topic: "control_plane.jobs",
        event_type: "job.enqueued",
        idempotency_key: "job:#{job.id}:enqueued",
        payload: %{"kind" => job.kind, "work_item_id" => job.work_item_id}
      })

      job
    end)
  end

  @spec request_approval(map()) :: {:ok, ApprovalRequest.t()} | {:error, persistence_error()}
  def request_approval(attrs) do
    transaction(fn ->
      job_id = attr(attrs, :job_id)
      job = fetch_job_for_update(job_id)
      now = SystemState.transaction_timestamp!()
      action = normalize_action(attr(attrs, :action, job.approval_action))
      expires_at = approval_expiry!(attr(attrs, :expires_at), now)

      cond do
        is_nil(action) ->
          Repo.rollback(:approval_not_required)

        job.approval_action != action ->
          Repo.rollback(:approval_action_mismatch)

        true ->
          approval =
            %ApprovalRequest{}
            |> ApprovalRequest.changeset(%{
              job_id: job.id,
              run_id: attr(attrs, :run_id),
              action: action,
              input_digest: job.approval_input_digest,
              status: :pending,
              requested_by: attr(attrs, :requested_by),
              reason: attr(attrs, :reason),
              context: attr(attrs, :context, %{}),
              expires_at: expires_at
            })
            |> insert_or_rollback()

          insert_audit!(%{
            actor: approval.requested_by,
            action: "approval.requested",
            target_type: "approval_request",
            target_id: approval.id,
            metadata: %{
              "job_id" => job.id,
              "approval_action" => action,
              "input_digest" => approval.input_digest
            }
          })

          insert_outbox!(%{
            aggregate_type: "approval_request",
            aggregate_id: approval.id,
            topic: "control_plane.approvals",
            event_type: "approval.requested",
            idempotency_key: "approval:#{approval.id}:requested",
            payload: %{
              "job_id" => job.id,
              "action" => action,
              "input_digest" => approval.input_digest
            }
          })

          approval
      end
    end)
  end

  @spec decide_approval(Ecto.UUID.t(), :approved | :rejected, map()) ::
          {:ok, ApprovalRequest.t()} | {:error, persistence_error()}
  def decide_approval(approval_id, decision, attrs) when decision in [:approved, :rejected] do
    transaction(fn ->
      approval =
        Repo.one(
          from(approval in ApprovalRequest,
            where: approval.id == ^approval_id,
            lock: "FOR UPDATE"
          )
        ) ||
          Repo.rollback(:approval_not_found)

      now = SystemState.transaction_timestamp!()

      cond do
        approval.status != :pending ->
          Repo.rollback(:approval_already_decided)

        expired?(approval.expires_at, now) ->
          approval
          |> Ecto.Changeset.change(status: :expired, decided_at: now)
          |> Repo.update!()

          {:error, :approval_expired}

        true ->
          decided =
            approval
            |> ApprovalRequest.decision_changeset(decision, attrs, now)
            |> insert_or_update_or_rollback()

          insert_audit!(%{
            actor: decided.decided_by,
            action: "approval.#{decision}",
            target_type: "approval_request",
            target_id: decided.id,
            metadata: %{"job_id" => decided.job_id, "input_digest" => decided.input_digest}
          })

          insert_outbox!(%{
            aggregate_type: "approval_request",
            aggregate_id: decided.id,
            topic: "control_plane.approvals",
            event_type: "approval.#{decision}",
            idempotency_key: "approval:#{decided.id}:#{decision}",
            payload: %{
              "job_id" => decided.job_id,
              "action" => decided.action,
              "input_digest" => decided.input_digest
            }
          })

          decided
      end
    end)
  end

  @spec claim_next_job(Ecto.UUID.t(), pos_integer(), String.t(), keyword()) ::
          {:ok, claim()} | {:error, persistence_error()}
  def claim_next_job(worker_id, credential_generation, lease_owner, opts \\ []) do
    with :ok <- validate_lease_owner(lease_owner),
         {:ok, lease_seconds} <- positive_option(opts, :lease_seconds, @default_lease_seconds),
         {:ok, test_now} <- optional_datetime_option(opts, :now) do
      transaction(fn ->
        now = SystemState.transaction_timestamp!(test_now)

        claim_next_job_in_transaction(
          worker_id,
          credential_generation,
          lease_owner,
          lease_seconds,
          now
        )
      end)
    end
  end

  @doc """
  Fences a bounded batch of expired running jobs for operator reconciliation.

  This is independent of worker availability. The `:now` option is accepted
  only through the existing test-clock gate.
  """
  @spec reconcile_expired_job_leases(keyword()) ::
          {:ok, non_neg_integer()} | {:error, persistence_error()}
  def reconcile_expired_job_leases(opts \\ []) when is_list(opts) do
    with {:ok, test_now} <- optional_datetime_option(opts, :now) do
      transaction(fn ->
        now = SystemState.transaction_timestamp!(test_now)
        fence_expired_jobs_for_reconciliation!(now)
      end)
    end
  end

  @spec renew_job_lease(
          Ecto.UUID.t(),
          Ecto.UUID.t(),
          pos_integer(),
          String.t(),
          non_neg_integer(),
          keyword()
        ) ::
          {:ok, Job.t()} | {:error, persistence_error()}
  def renew_job_lease(
        job_id,
        worker_id,
        credential_generation,
        lease_token,
        fencing_token,
        opts \\ []
      ) do
    with {:ok, lease_seconds} <- positive_option(opts, :lease_seconds, @default_lease_seconds),
         {:ok, test_now} <- optional_datetime_option(opts, :now) do
      transaction(fn ->
        now = SystemState.transaction_timestamp!(test_now)
        fetch_authenticated_worker_for_update(worker_id, credential_generation)
        job = fetch_job_for_update(job_id)
        ensure_active_lease!(job, worker_id, lease_token, fencing_token, now)
        run = fetch_active_run_for_update(job)
        renew_locked_job_and_run(job, run, lease_seconds, now)
      end)
    end
  end

  @spec renew_run_lease(
          Ecto.UUID.t(),
          Ecto.UUID.t(),
          pos_integer(),
          String.t(),
          non_neg_integer(),
          keyword()
        ) ::
          {:ok, Job.t()} | {:error, persistence_error()}
  def renew_run_lease(
        run_id,
        worker_id,
        credential_generation,
        lease_token,
        fencing_token,
        opts \\ []
      ) do
    with {:ok, lease_seconds} <- positive_option(opts, :lease_seconds, @default_lease_seconds),
         {:ok, test_now} <- optional_datetime_option(opts, :now) do
      transaction(fn ->
        now = SystemState.transaction_timestamp!(test_now)
        fetch_authenticated_worker_for_update(worker_id, credential_generation)
        {run, job} = fetch_current_run_and_job_for_update(run_id, worker_id)
        ensure_active_lease!(job, worker_id, lease_token, fencing_token, now)
        renew_locked_job_and_run(job, run, lease_seconds, now)
      end)
    end
  end

  @spec append_run_event(Ecto.UUID.t(), pos_integer(), String.t(), non_neg_integer(), map()) ::
          {:ok, RunEvent.t()} | {:error, persistence_error()}
  def append_run_event(run_id, credential_generation, lease_token, fencing_token, attrs) do
    transaction(fn ->
      now = SystemState.transaction_timestamp!()
      candidate = Repo.get(Run, run_id) || Repo.rollback(:run_not_found)
      fetch_authenticated_worker_for_update(candidate.worker_id, credential_generation)
      {run, job} = fetch_current_run_and_job_for_update(run_id, candidate.worker_id)
      ensure_active_lease!(job, run.worker_id, lease_token, fencing_token, now)

      append_worker_event_in_transaction(
        run,
        attrs,
        now,
        attr(attrs, :source, "worker:#{run.worker_id}")
      )
    end)
  end

  @spec append_worker_run_event(
          Ecto.UUID.t(),
          Ecto.UUID.t(),
          pos_integer(),
          String.t(),
          non_neg_integer(),
          map()
        ) ::
          {:ok, RunEvent.t()} | {:error, persistence_error()}
  def append_worker_run_event(
        run_id,
        worker_id,
        credential_generation,
        lease_token,
        fencing_token,
        attrs
      ) do
    transaction(fn ->
      now = SystemState.transaction_timestamp!()
      fetch_authenticated_worker_for_update(worker_id, credential_generation)
      {run, job} = fetch_current_run_and_job_for_update(run_id, worker_id)
      ensure_active_lease!(job, worker_id, lease_token, fencing_token, now)

      append_worker_event_in_transaction(run, attrs, now, "worker:#{worker_id}")
    end)
  end

  defp append_worker_event_in_transaction(run, attrs, now, source) do
    source_sequence = attr(attrs, :source_sequence)
    kind = attr(attrs, :kind)
    payload = attr(attrs, :payload, %{})
    occurred_at = attr(attrs, :occurred_at, now)

    validate_worker_event_identity!(source, source_sequence)

    existing_event =
      Repo.one(
        from(event in RunEvent,
          where:
            event.run_id == ^run.id and event.source == ^source and
              event.source_sequence == ^source_sequence
        )
      )

    resolve_worker_event(existing_event, run, kind, payload, occurred_at, source, source_sequence)
  end

  defp validate_worker_event_identity!(source, source_sequence) do
    if not is_binary(source) or String.trim(source) == "",
      do: Repo.rollback(:invalid_event_source)

    if not is_integer(source_sequence) or source_sequence <= 0,
      do: Repo.rollback(:invalid_source_sequence)

    :ok
  end

  defp resolve_worker_event(nil, run, kind, payload, occurred_at, source, source_sequence) do
    append_run_event!(run, kind, payload, occurred_at, source, source_sequence)
  end

  defp resolve_worker_event(
         %RunEvent{kind: kind, payload: payload} = event,
         _run,
         kind,
         payload,
         _at,
         _source,
         _seq
       ) do
    event
  end

  defp resolve_worker_event(
         %RunEvent{},
         _run,
         _kind,
         _payload,
         _occurred_at,
         _source,
         _source_sequence
       ) do
    Repo.rollback(:event_idempotency_conflict)
  end

  @spec finish_job(
          Ecto.UUID.t(),
          Ecto.UUID.t(),
          pos_integer(),
          String.t(),
          non_neg_integer(),
          Job.status(),
          map()
        ) ::
          {:ok, %{job: Job.t(), run: Run.t()}} | {:error, persistence_error()}
  def finish_job(
        job_id,
        worker_id,
        credential_generation,
        lease_token,
        fencing_token,
        outcome,
        attrs \\ %{}
      )
      when outcome in @terminal_outcomes do
    transaction(fn ->
      now = SystemState.transaction_timestamp!()
      fetch_authenticated_worker_for_update(worker_id, credential_generation)
      job = fetch_job_for_update(job_id)
      ensure_active_lease!(job, worker_id, lease_token, fencing_token, now)
      run = fetch_active_run_for_update(job)

      finish_locked_job_and_run(job, run, worker_id, outcome, attrs, now)
    end)
  end

  @spec finish_run(
          Ecto.UUID.t(),
          Ecto.UUID.t(),
          pos_integer(),
          String.t(),
          non_neg_integer(),
          Job.status(),
          map()
        ) ::
          {:ok, %{job: Job.t(), run: Run.t()}} | {:error, persistence_error()}
  def finish_run(
        run_id,
        worker_id,
        credential_generation,
        lease_token,
        fencing_token,
        outcome,
        attrs \\ %{}
      )
      when outcome in @terminal_outcomes do
    transaction(fn ->
      now = SystemState.transaction_timestamp!()
      fetch_authenticated_worker_for_update(worker_id, credential_generation)
      {run, job} = fetch_current_run_and_job_for_update(run_id, worker_id)
      ensure_active_lease!(job, worker_id, lease_token, fencing_token, now)

      finish_locked_job_and_run(job, run, worker_id, outcome, attrs, now)
    end)
  end

  @doc """
  Authorizes a current agent run to request a short-lived Git credential for
  its assigned GitHub repository.

  This performs only the durable authorization decision; the privileged GitHub
  App client remains outside the database transaction. Protected job kinds can
  never obtain repository credentials through this path.
  """
  @spec authorize_repository_credentials(
          Ecto.UUID.t(),
          Ecto.UUID.t(),
          pos_integer(),
          String.t(),
          non_neg_integer(),
          :fetch | :push
        ) ::
          {:ok,
           %{
             authorized_at: DateTime.t(),
             job: Job.t(),
             repository: Repository.t(),
             run: Run.t()
           }}
          | {:error, persistence_error()}
  def authorize_repository_credentials(
        run_id,
        worker_id,
        credential_generation,
        lease_token,
        fencing_token,
        purpose
      ),
      do:
        authorize_repository_credentials(
          run_id,
          worker_id,
          credential_generation,
          lease_token,
          fencing_token,
          purpose,
          []
        )

  @spec authorize_repository_credentials(
          Ecto.UUID.t(),
          Ecto.UUID.t(),
          pos_integer(),
          String.t(),
          non_neg_integer(),
          :fetch | :push,
          keyword()
        ) ::
          {:ok,
           %{
             authorized_at: DateTime.t(),
             job: Job.t(),
             repository: Repository.t(),
             run: Run.t()
           }}
          | {:error, persistence_error()}
  def authorize_repository_credentials(
        run_id,
        worker_id,
        credential_generation,
        lease_token,
        fencing_token,
        purpose,
        opts
      )
      when purpose in [:fetch, :push] and is_list(opts) do
    with {:ok, rate_limit} <- repository_credential_rate_limit_options(opts),
         {:ok, test_now} <- optional_datetime_option(opts, :now) do
      transaction(fn ->
        authorize_repository_credentials_in_transaction(
          run_id,
          worker_id,
          credential_generation,
          lease_token,
          fencing_token,
          purpose,
          %{rate_limit: rate_limit, test_now: test_now}
        )
      end)
    end
  end

  def authorize_repository_credentials(
        _run_id,
        _worker_id,
        _credential_generation,
        _lease_token,
        _fencing_token,
        _purpose,
        _opts
      ),
      do: {:error, :invalid_repository_credential_purpose}

  @doc """
  Revalidates a repository-credential authorization after the external provider
  call and before credential material is returned. This does not reserve a
  second rate-limit slot or write a second authorization audit event.
  """
  @spec confirm_repository_credentials(
          Ecto.UUID.t(),
          Ecto.UUID.t(),
          pos_integer(),
          String.t(),
          non_neg_integer(),
          Repository.t()
        ) :: {:ok, :ok} | {:error, persistence_error()}
  def confirm_repository_credentials(
        run_id,
        worker_id,
        credential_generation,
        lease_token,
        fencing_token,
        %Repository{} = expected_repository
      ) do
    transaction(fn ->
      now = SystemState.transaction_timestamp!()
      worker = fetch_authenticated_worker_for_update(worker_id, credential_generation)
      ensure_current_registration!(worker)
      {_run, job} = fetch_current_run_and_job_for_update(run_id, worker_id)
      ensure_active_lease!(job, worker_id, lease_token, fencing_token, now)

      if job.kind != :agent or not is_nil(job.approval_action) or
           job.repository_id != expected_repository.id do
        Repo.rollback(:repository_credentials_not_allowed)
      end

      repository =
        Repo.get(Repository, job.repository_id) || Repo.rollback(:repository_not_found)

      unless same_repository_binding?(repository, expected_repository),
        do: Repo.rollback(:repository_credentials_not_allowed)

      :ok
    end)
  end

  def confirm_repository_credentials(
        _run_id,
        _worker_id,
        _credential_generation,
        _lease_token,
        _fencing_token,
        _expected_repository
      ),
      do: {:error, :invalid_repository_credential_confirmation}

  @doc """
  Records a bounded, non-sensitive GitHub App configuration failure against the
  still-current run so the operator can distinguish it from a transient
  provider outage. The lease is revalidated before any job or audit state is
  changed.
  """
  @spec record_repository_credential_configuration_error(
          Ecto.UUID.t(),
          Ecto.UUID.t(),
          pos_integer(),
          String.t(),
          non_neg_integer(),
          atom()
        ) :: {:ok, Job.t()} | {:error, persistence_error()}
  def record_repository_credential_configuration_error(
        run_id,
        worker_id,
        credential_generation,
        lease_token,
        fencing_token,
        code
      )
      when is_atom(code) do
    code_string = Atom.to_string(code)

    if Regex.match?(~r/\A[a-z][a-z0-9_]{0,99}\z/, code_string) do
      transaction(fn ->
        now = SystemState.transaction_timestamp!()
        fetch_authenticated_worker_for_update(worker_id, credential_generation)
        {_run, job} = fetch_current_run_and_job_for_update(run_id, worker_id)
        ensure_active_lease!(job, worker_id, lease_token, fencing_token, now)

        updated_job =
          job
          |> Job.changeset(%{
            last_error: "repository_credential_configuration_error:#{code_string}"
          })
          |> insert_or_update_or_rollback()

        insert_audit!(%{
          actor: "worker:#{worker_id}",
          action: "repository_credential.configuration_error",
          target_type: "run",
          target_id: run_id,
          metadata: %{"job_id" => job.id, "code" => code_string}
        })

        updated_job
      end)
    else
      {:error, :invalid_repository_credential_error_code}
    end
  end

  def record_repository_credential_configuration_error(
        _run_id,
        _worker_id,
        _credential_generation,
        _lease_token,
        _fencing_token,
        _code
      ),
      do: {:error, :invalid_repository_credential_error_code}

  defp add_dependency_in_transaction(attrs, actor) do
    lock_dependency_graph!()
    changeset = JobDependency.changeset(%JobDependency{}, attrs)
    job_id = Ecto.Changeset.get_field(changeset, :job_id)
    prerequisite_id = Ecto.Changeset.get_field(changeset, :depends_on_job_id)

    if changeset.valid?, do: lock_dependency_jobs!(job_id, prerequisite_id)
    dependency = insert_or_rollback(changeset)

    if job_dependency_cycle?(dependency.job_id), do: Repo.rollback(:job_dependency_cycle)

    insert_audit!(%{
      actor: actor,
      action: "job.dependency_added",
      target_type: "job_dependency",
      target_id: dependency.id,
      metadata: %{
        "job_id" => dependency.job_id,
        "depends_on_job_id" => dependency.depends_on_job_id
      }
    })

    dependency
  end

  defp create_operator_coordination_message_in_transaction(
         job_id,
         client_message_id,
         attrs
       ) do
    job = fetch_job_for_update(job_id)
    ensure_messageable_job!(job)
    persist_operator_coordination_message!(client_message_id, attrs)
  end

  defp persist_operator_coordination_message(job_id, client_message_id, attrs) do
    result =
      transaction(fn ->
        create_operator_coordination_message_in_transaction(job_id, client_message_id, attrs)
      end)

    case result do
      {:error, %Ecto.Changeset{} = changeset} ->
        recover_operator_message_retry(client_message_id, attrs, changeset)

      result ->
        result
    end
  end

  defp ensure_messageable_job!(%Job{kind: :agent}), do: :ok
  defp ensure_messageable_job!(_job), do: Repo.rollback(:job_not_messageable)

  defp persist_operator_coordination_message!(client_message_id, attrs) do
    case existing_operator_message(client_message_id) do
      %Message{} = existing ->
        ensure_same_operator_message!(existing, attrs)
        existing

      nil ->
        message = insert_or_rollback(Message.changeset(%Message{}, attrs))
        insert_message_evidence!(message)
        message
    end
  end

  defp acknowledge_operator_message_in_transaction(message_id, operator) do
    message =
      Repo.one(
        from(message in Message,
          where: message.id == ^message_id,
          lock: "FOR UPDATE"
        )
      ) || Repo.rollback(:message_not_found)

    unless message.recipient == "operator", do: Repo.rollback(:message_not_operator_targeted)
    mark_operator_message_acknowledged!(message, operator)
  end

  defp mark_operator_message_acknowledged!(%Message{read_at: nil} = message, operator) do
    now = SystemState.transaction_timestamp!()

    acknowledged =
      message
      |> Ecto.Changeset.change(
        read_at: now,
        delivered_at: message.delivered_at || now
      )
      |> Repo.update!()

    insert_audit!(%{
      actor: operator,
      action: "message.acknowledged",
      target_type: "message",
      target_id: acknowledged.id,
      metadata: %{"job_id" => acknowledged.job_id}
    })

    acknowledged
  end

  defp mark_operator_message_acknowledged!(message, _operator), do: message

  defp list_coordination_messages_in_transaction(
         run_id,
         worker_id,
         credential_generation,
         lease_token,
         fencing_token,
         options
       ) do
    now = SystemState.transaction_timestamp!(options.test_now)
    fetch_authenticated_worker_for_update(worker_id, credential_generation)
    {run, job} = fetch_current_run_and_job_for_update(run_id, worker_id)
    ensure_active_lease!(job, worker_id, lease_token, fencing_token, now)

    page =
      worker_coordination_page!(
        run.coordination_context_manifest,
        options.after_message_id,
        options.limit
      )

    page
    |> Map.put(:messages, mark_messages_delivered!(page.messages, now))
    |> Map.put(:context, CoordinationContext.summary(run.coordination_context_manifest))
  end

  defp worker_coordination_page!(manifest, after_message_id, limit) do
    case CoordinationContext.worker_page(manifest, after_message_id, limit) do
      {:ok, page} -> page
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp append_worker_coordination_message_in_transaction(
         run_id,
         worker_id,
         credential_generation,
         lease_token,
         fencing_token,
         attrs
       ) do
    now = SystemState.transaction_timestamp!()
    fetch_authenticated_worker_for_update(worker_id, credential_generation)
    {run, job} = fetch_current_run_and_job_for_update(run_id, worker_id)
    ensure_active_lease!(job, worker_id, lease_token, fencing_token, now)
    persist_worker_coordination_message!(run, job, worker_id, attrs)
  end

  defp persist_worker_coordination_message!(run, job, worker_id, attrs) do
    case existing_worker_message(run.id, attrs.client_message_id) do
      %Message{} = existing ->
        ensure_same_worker_message!(existing, attrs.body, attrs.kind, attrs.recipient)
        existing

      nil ->
        message = insert_worker_coordination_message!(run, job, worker_id, attrs)
        insert_message_evidence!(message)
        message
    end
  end

  defp insert_worker_coordination_message!(run, job, worker_id, attrs) do
    %Message{}
    |> Message.changeset(%{
      job_id: job.id,
      run_id: run.id,
      sender: "worker:#{worker_id}",
      recipient: attrs.recipient,
      kind: attrs.kind,
      body: attrs.body,
      payload: %{},
      client_message_id: attrs.client_message_id
    })
    |> insert_or_rollback()
  end

  defp acknowledge_coordination_messages_in_transaction(
         run_id,
         worker_id,
         credential_generation,
         lease_token,
         fencing_token,
         message_ids
       ) do
    now = SystemState.transaction_timestamp!()
    fetch_authenticated_worker_for_update(worker_id, credential_generation)
    {run, job} = fetch_current_run_and_job_for_update(run_id, worker_id)
    ensure_active_lease!(job, worker_id, lease_token, fencing_token, now)
    ensure_coordination_messages_acknowledgeable!(run.coordination_context_manifest, message_ids)

    {count, _rows} =
      Message
      |> where(
        [message],
        message.id in ^message_ids and
          message.recipient in ^@worker_visible_message_recipients
      )
      |> Repo.update_all(set: [read_at: now])

    unless count == length(message_ids), do: Repo.rollback(:invalid_coordination_message_ids)
    count
  end

  defp ensure_coordination_messages_acknowledgeable!(manifest, message_ids) do
    case CoordinationContext.ensure_acknowledgeable(manifest, message_ids) do
      :ok -> :ok
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp authorize_repository_credentials_in_transaction(
         run_id,
         worker_id,
         credential_generation,
         lease_token,
         fencing_token,
         purpose,
         options
       ) do
    now = SystemState.transaction_timestamp!(options.test_now)
    fetch_authenticated_worker_for_update(worker_id, credential_generation)
    {run, job} = fetch_current_run_and_job_for_update(run_id, worker_id)
    ensure_active_lease!(job, worker_id, lease_token, fencing_token, now)
    ensure_repository_credentials_job_allowed!(job)

    repository = Repo.get(Repository, job.repository_id) || Repo.rollback(:repository_not_found)
    ensure_repository_credentials_repository_allowed!(repository)
    ensure_worker_repository_scope!(worker_id, repository.id)

    bucket =
      reserve_repository_credential_slot!(
        run.id,
        purpose,
        now,
        options.rate_limit.max_issuances_per_purpose,
        options.rate_limit.window_seconds
      )

    insert_audit!(%{
      actor: "worker:#{worker_id}",
      action: "repository_credential.#{purpose}.authorized",
      target_type: "run",
      target_id: run.id,
      metadata: %{
        "repository_id" => repository.id,
        "job_id" => job.id,
        "fencing_token" => fencing_token,
        "rate_limit_request_count" => bucket.request_count,
        "rate_limit_window_started_at" => DateTime.to_iso8601(bucket.window_started_at)
      }
    })

    %{authorized_at: now, run: run, job: job, repository: repository}
  end

  defp ensure_repository_credentials_job_allowed!(%Job{
         kind: :agent,
         approval_action: nil
       }),
       do: :ok

  defp ensure_repository_credentials_job_allowed!(_job),
    do: Repo.rollback(:repository_credentials_not_allowed)

  defp ensure_repository_credentials_repository_allowed!(%Repository{provider: :github}),
    do: :ok

  defp ensure_repository_credentials_repository_allowed!(_repository),
    do: Repo.rollback(:repository_credentials_not_allowed)

  defp ensure_worker_repository_scope!(worker_id, repository_id) do
    WorkerRepositoryScope
    |> where(
      [scope],
      scope.worker_id == ^worker_id and scope.repository_id == ^repository_id
    )
    |> lock("FOR KEY SHARE")
    |> Repo.one()
    |> case do
      %WorkerRepositoryScope{} -> :ok
      nil -> Repo.rollback(:repository_credentials_not_allowed)
    end
  end

  defp repository_credential_rate_limit_options(opts) do
    config =
      Application.get_env(
        :symphony_elixir,
        :repository_credential_rate_limit,
        max_issuances_per_purpose: @default_repository_credential_max_issuances,
        window_seconds: @default_repository_credential_window_seconds
      )

    if Keyword.keyword?(opts) and Keyword.keyword?(config) do
      with {:ok, max_issuances_per_purpose} <-
             bounded_integer_value(
               Keyword.get(
                 opts,
                 :max_issuances_per_purpose,
                 Keyword.get(
                   config,
                   :max_issuances_per_purpose,
                   @default_repository_credential_max_issuances
                 )
               ),
               1,
               @maximum_repository_credential_max_issuances
             ),
           {:ok, window_seconds} <-
             bounded_integer_value(
               Keyword.get(
                 opts,
                 :window_seconds,
                 Keyword.get(
                   config,
                   :window_seconds,
                   @default_repository_credential_window_seconds
                 )
               ),
               @minimum_repository_credential_window_seconds,
               @maximum_repository_credential_window_seconds
             ) do
        {:ok,
         %{
           max_issuances_per_purpose: max_issuances_per_purpose,
           window_seconds: window_seconds
         }}
      else
        _error -> {:error, :invalid_repository_credential_rate_limit}
      end
    else
      {:error, :invalid_repository_credential_rate_limit}
    end
  end

  defp same_repository_binding?(repository, expected_repository) do
    repository.id == expected_repository.id and
      repository.provider == :github and
      expected_repository.provider == :github and
      repository.full_name == expected_repository.full_name and
      repository.github_repository_id == expected_repository.github_repository_id and
      repository.clone_url == expected_repository.clone_url
  end

  defp reserve_repository_credential_slot!(run_id, purpose, now, maximum, window_seconds) do
    initial_changeset =
      RepositoryCredentialRateLimit.changeset(%RepositoryCredentialRateLimit{}, %{
        run_id: run_id,
        purpose: purpose,
        window_started_at: now,
        request_count: 0
      })

    case Repo.insert(initial_changeset,
           on_conflict: :nothing,
           conflict_target: [:run_id, :purpose]
         ) do
      {:ok, _rate_limit} -> :ok
      {:error, invalid_changeset} -> Repo.rollback(invalid_changeset)
    end

    bucket =
      Repo.one(
        from(rate_limit in RepositoryCredentialRateLimit,
          where: rate_limit.run_id == ^run_id and rate_limit.purpose == ^purpose,
          lock: "FOR UPDATE"
        )
      ) || Repo.rollback(:repository_credential_rate_limit_unavailable)

    window_ends_at = DateTime.add(bucket.window_started_at, window_seconds, :second)

    cond do
      DateTime.compare(now, window_ends_at) != :lt ->
        update_repository_credential_bucket!(bucket, now, 1)

      bucket.request_count < maximum ->
        update_repository_credential_bucket!(
          bucket,
          bucket.window_started_at,
          bucket.request_count + 1
        )

      true ->
        retry_after = repository_credential_retry_after(window_ends_at, now, window_seconds)
        Repo.rollback({:repository_credential_rate_limited, retry_after})
    end
  end

  defp update_repository_credential_bucket!(bucket, window_started_at, request_count) do
    bucket
    |> RepositoryCredentialRateLimit.changeset(%{
      window_started_at: window_started_at,
      request_count: request_count
    })
    |> insert_or_update_or_rollback()
  end

  defp repository_credential_retry_after(window_ends_at, now, window_seconds) do
    window_ends_at
    |> DateTime.diff(now, :millisecond)
    |> max(1)
    |> Kernel.+(999)
    |> div(1_000)
    |> min(window_seconds)
  end

  defp finish_locked_job_and_run(job, run, worker_id, outcome, attrs, now) do
    attrs = redact_completion_error(attrs)
    ensure_completion_requirements!(job, outcome, attrs)

    completed_job =
      job
      |> Job.changeset(%{
        status: outcome,
        completed_at: now,
        lease_owner: nil,
        lease_expires_at: nil,
        lease_token_digest: nil,
        lease_system_fencing_epoch: 0,
        last_error: attr(attrs, :error)
      })
      |> insert_or_update_or_rollback()

    completed_run =
      run
      |> Run.changeset(run_completion_attrs(outcome, attrs, now))
      |> insert_or_update_or_rollback()

    maybe_insert_terminal_coordination_message!(completed_job, completed_run, worker_id, outcome)

    append_coordinator_run_event!(
      completed_run,
      "run.#{outcome}",
      attr(attrs, :event_payload, %{}),
      now
    )

    insert_audit!(%{
      actor: attr(attrs, :actor, "worker:#{worker_id}"),
      action: "job.#{outcome}",
      target_type: "job",
      target_id: job.id,
      metadata: %{"run_id" => run.id, "attempt_number" => run.attempt_number}
    })

    insert_outbox!(%{
      aggregate_type: "job",
      aggregate_id: job.id,
      topic: "control_plane.jobs",
      event_type: "job.#{outcome}",
      idempotency_key: "job:#{job.id}:run:#{run.id}:#{outcome}",
      payload: %{"run_id" => run.id, "worker_id" => worker_id}
    })

    %{job: completed_job, run: completed_run}
  end

  defp ensure_completion_requirements!(job, :succeeded, attrs) do
    metadata = attr(attrs, :metadata, %{})
    head_sha = attr(metadata, :head_sha)

    if github_pull_request_job?(job) and not valid_commit_sha?(head_sha),
      do: Repo.rollback(:missing_completed_head_sha)

    :ok
  end

  defp ensure_completion_requirements!(_job, _outcome, _attrs), do: :ok

  defp github_pull_request_job?(%Job{kind: :agent, payload: payload}) when is_map(payload) do
    is_map(attr(payload, :pull_request)) and is_binary(attr(payload, :branch))
  end

  defp github_pull_request_job?(_job), do: false

  defp valid_commit_sha?(value) when is_binary(value),
    do: Regex.match?(~r/\A(?:[a-fA-F0-9]{40}|[a-fA-F0-9]{64})\z/, value)

  defp valid_commit_sha?(_value), do: false

  defp redact_completion_error(attrs) when is_map(attrs) do
    case attr(attrs, :error) do
      error when is_binary(error) ->
        redacted =
          if SecretGuard.secret_material_path(error), do: @redacted_completion_error, else: error

        attrs
        |> Map.delete("error")
        |> Map.put(:error, redacted)

      _error ->
        attrs
    end
  end

  defp fence_worker_jobs!(worker_id, credential_generation, now) do
    jobs =
      Job
      |> where([job], job.assigned_worker_id == ^worker_id and job.status == :running)
      |> order_by([job], asc: job.id)
      |> lock("FOR UPDATE")
      |> Repo.all()

    Enum.each(jobs, fn job ->
      run =
        Repo.one(
          from(run in Run,
            where: run.job_id == ^job.id and run.status == :running,
            lock: "FOR UPDATE"
          )
        )

      if run do
        canceled_run =
          run
          |> Run.changeset(%{
            status: :canceled,
            finished_at: now,
            heartbeat_at: now,
            error: "worker credential revoked or rotated"
          })
          |> insert_or_update_or_rollback()

        append_coordinator_run_event!(
          canceled_run,
          "run.canceled",
          %{"reason" => "worker_credential_fenced"},
          now
        )
      end

      job
      |> Job.changeset(%{
        status: :reconciliation_required,
        assigned_worker_id: nil,
        available_at: now,
        lease_owner: nil,
        lease_expires_at: nil,
        lease_token_digest: nil,
        lease_system_fencing_epoch: 0,
        completed_at: nil,
        last_error: "worker_credential_fenced_reconciliation_required"
      })
      |> insert_or_update_or_rollback()

      insert_audit!(%{
        actor: "coordinator",
        action: "job.reconciliation_required",
        target_type: "job",
        target_id: job.id,
        metadata: %{
          "worker_id" => worker_id,
          "credential_generation" => credential_generation,
          "reason" => "worker_credential_fenced",
          "resulting_status" => "reconciliation_required"
        }
      })

      insert_outbox!(%{
        aggregate_type: "job",
        aggregate_id: job.id,
        topic: "control_plane.jobs",
        event_type: "job.reconciliation_required",
        idempotency_key: "job:#{job.id}:worker-credential-fenced:#{credential_generation}:reconciliation-required",
        payload: %{
          "worker_id" => worker_id,
          "credential_generation" => credential_generation,
          "reason" => "worker_credential_fenced"
        }
      })
    end)

    length(jobs)
  end

  @spec healthcheck() :: :ok | {:error, term()}
  def healthcheck do
    case SQL.query(Repo, "SELECT 1", []) do
      {:ok, _result} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp claim_next_job_in_transaction(
         worker_id,
         credential_generation,
         lease_owner,
         lease_seconds,
         now
       ) do
    worker = fetch_authenticated_worker_for_update(worker_id, credential_generation)

    cond do
      worker.registered_credential_generation != worker.credential_generation ->
        Repo.rollback(:worker_registration_required)

      worker.status != :online ->
        Repo.rollback(:worker_not_online)

      worker.draining ->
        Repo.rollback(:worker_draining)

      true ->
        fence_expired_jobs_for_reconciliation!(now)

        if active_job_count(worker.id, now) >= worker.max_concurrency,
          do: Repo.rollback(:worker_at_capacity),
          else: claim_available_job(worker, lease_owner, lease_seconds, now)
    end
  end

  defp fence_expired_jobs_for_reconciliation!(now) do
    expired_jobs =
      Job
      |> where(
        [job],
        job.status == :running and not is_nil(job.lease_expires_at) and
          job.lease_expires_at <= ^now
      )
      |> order_by([job], asc: job.lease_expires_at, asc: job.id)
      |> limit(25)
      |> lock("FOR UPDATE SKIP LOCKED")
      |> Repo.all()

    Enum.each(expired_jobs, &fence_expired_job_for_reconciliation!(&1, now))
    length(expired_jobs)
  end

  defp fence_expired_job_for_reconciliation!(job, now) do
    prior_worker_id = job.assigned_worker_id
    expire_previous_run!(job, now)

    job
    |> Job.changeset(%{
      status: :reconciliation_required,
      assigned_worker_id: nil,
      lease_owner: nil,
      lease_expires_at: nil,
      lease_token_digest: nil,
      lease_system_fencing_epoch: 0,
      last_error: "lease_expired_reconciliation_required"
    })
    |> insert_or_update_or_rollback()

    insert_audit!(%{
      actor: "coordinator",
      action: "job.reconciliation_required",
      target_type: "job",
      target_id: job.id,
      metadata: %{
        "attempt_number" => job.attempt_count,
        "prior_worker_id" => prior_worker_id,
        "reason" => "lease_expired"
      }
    })

    insert_outbox!(%{
      aggregate_type: "job",
      aggregate_id: job.id,
      topic: "control_plane.jobs",
      event_type: "job.reconciliation_required",
      idempotency_key: "job:#{job.id}:attempt:#{job.attempt_count}:reconciliation-required",
      payload: %{
        "attempt_number" => job.attempt_count,
        "prior_worker_id" => prior_worker_id,
        "reason" => "lease_expired"
      }
    })
  end

  defp claim_available_job(worker, lease_owner, lease_seconds, now) do
    case next_claimable_job(worker, now) do
      nil ->
        {:error, :no_job_available}

      %Job{kind: :agent, approval_action: nil} = job ->
        expire_previous_run!(job, now)
        consume_approval!(job, now)
        coordination_context_manifest = coordination_context_manifest!(job.id, now)
        lease_token = generate_lease_token()
        fencing_token = max(worker.fencing_generation, job.lease_fencing_token) + 1

        fenced_worker =
          worker
          |> Worker.changeset(%{fencing_generation: fencing_token})
          |> insert_or_update_or_rollback()

        claimed_job =
          job
          |> Job.changeset(%{
            status: :running,
            assigned_worker_id: fenced_worker.id,
            lease_owner: lease_owner,
            lease_expires_at: DateTime.add(now, lease_seconds, :second),
            lease_token_digest: Digest.secret_digest(lease_token),
            lease_fencing_token: fencing_token,
            lease_system_fencing_epoch: worker.system_fencing_epoch,
            claimed_at: now,
            completed_at: nil,
            attempt_count: job.attempt_count + 1,
            last_error: nil
          })
          |> insert_or_update_or_rollback()

        run =
          %Run{}
          |> Run.changeset(%{
            job_id: claimed_job.id,
            worker_id: fenced_worker.id,
            attempt_number: claimed_job.attempt_count,
            status: :running,
            started_at: now,
            heartbeat_at: now,
            metadata: %{},
            coordination_context_manifest: coordination_context_manifest
          })
          |> insert_or_rollback()

        append_coordinator_run_event!(
          run,
          "run.started",
          %{
            "lease_owner" => lease_owner,
            "fencing_token" => fencing_token,
            "system_fencing_epoch" => worker.system_fencing_epoch
          },
          now
        )

        insert_audit!(%{
          actor: "worker:#{worker.id}",
          action: "job.claimed",
          target_type: "job",
          target_id: job.id,
          metadata: %{
            "run_id" => run.id,
            "attempt_number" => run.attempt_number,
            "fencing_token" => fencing_token,
            "system_fencing_epoch" => worker.system_fencing_epoch
          }
        })

        insert_outbox!(%{
          aggregate_type: "job",
          aggregate_id: job.id,
          topic: "control_plane.jobs",
          event_type: "job.claimed",
          idempotency_key: "job:#{job.id}:run:#{run.id}:claimed",
          payload: %{
            "run_id" => run.id,
            "worker_id" => worker.id,
            "fencing_token" => fencing_token,
            "system_fencing_epoch" => worker.system_fencing_epoch
          }
        })

        %{
          job: Repo.preload(claimed_job, :repository),
          run: run,
          lease_token: lease_token,
          fencing_token: fencing_token
        }

      %Job{} ->
        Repo.rollback(:job_kind_not_executable)
    end
  end

  defp next_claimable_job(worker, now) do
    from(job in Job,
      join: scope in WorkerRepositoryScope,
      on: scope.repository_id == job.repository_id and scope.worker_id == ^worker.id,
      where: job.kind == :agent and is_nil(job.approval_action),
      where: job.status == :queued,
      where: job.available_at <= ^now,
      where: job.attempt_count < job.max_attempts,
      where: is_nil(job.assigned_worker_id) or job.assigned_worker_id == ^worker.id,
      where:
        fragment(
          "? <@ ?",
          job.required_capabilities,
          type(^worker.capabilities, {:array, :string})
        ),
      where:
        fragment(
          """
          NOT EXISTS (
            SELECT 1
            FROM job_dependencies dependency
            JOIN jobs prerequisite ON prerequisite.id = dependency.depends_on_job_id
            WHERE dependency.job_id = ?
              AND prerequisite.status <> 'succeeded'
          )
          """,
          job.id
        ),
      order_by: [desc: job.priority, asc: job.available_at, asc: job.inserted_at],
      limit: 1,
      lock: "FOR UPDATE SKIP LOCKED"
    )
    |> Repo.one()
  end

  defp active_job_count(worker_id, now) do
    from(job in Job,
      where:
        job.assigned_worker_id == ^worker_id and job.status == :running and
          not is_nil(job.lease_expires_at) and job.lease_expires_at > ^now
    )
    |> Repo.aggregate(:count)
  end

  defp expire_previous_run!(%Job{status: :running} = job, now) do
    case Repo.one(
           from(run in Run,
             where: run.job_id == ^job.id and run.status == :running,
             lock: "FOR UPDATE"
           )
         ) do
      nil ->
        :ok

      run ->
        timed_out_run =
          run
          |> Run.changeset(%{
            status: :timed_out,
            finished_at: now,
            heartbeat_at: now,
            error: "job lease expired"
          })
          |> insert_or_update_or_rollback()

        append_coordinator_run_event!(
          timed_out_run,
          "run.timed_out",
          %{"reason" => "job lease expired"},
          now
        )

        :ok
    end
  end

  defp expire_previous_run!(_job, _now), do: :ok

  defp consume_approval!(%Job{approval_action: nil}, _now), do: :ok

  defp append_coordinator_run_event!(run, kind, payload, occurred_at) do
    source_sequence = next_source_sequence(run.id, "coordinator")
    append_run_event!(run, kind, payload, occurred_at, "coordinator", source_sequence)
  end

  defp append_run_event!(run, kind, payload, occurred_at, source, source_sequence) do
    next_sequence =
      from(event in RunEvent,
        where: event.run_id == ^run.id,
        select: coalesce(max(event.sequence), 0)
      )
      |> Repo.one()
      |> Kernel.+(1)

    %RunEvent{}
    |> RunEvent.changeset(%{
      run_id: run.id,
      job_id: run.job_id,
      worker_id: run.worker_id,
      sequence: next_sequence,
      source: source,
      source_sequence: source_sequence,
      kind: kind,
      payload: payload,
      occurred_at: occurred_at
    })
    |> insert_or_rollback()
  end

  defp next_source_sequence(run_id, source) do
    from(event in RunEvent,
      where: event.run_id == ^run_id and event.source == ^source,
      select: coalesce(max(event.source_sequence), 0)
    )
    |> Repo.one()
    |> Kernel.+(1)
  end

  defp fetch_job_for_update(job_id) do
    Repo.one(from(job in Job, where: job.id == ^job_id, lock: "FOR UPDATE")) ||
      Repo.rollback(:job_not_found)
  end

  defp fetch_worker_for_update(worker_id) do
    Repo.one(from(worker in Worker, where: worker.id == ^worker_id, lock: "FOR UPDATE")) ||
      Repo.rollback(:worker_not_found)
  end

  defp fetch_authenticated_worker_for_update(worker_id, credential_generation) do
    system_fencing_epoch = SystemState.lock_worker_epoch!()
    worker = fetch_worker_for_update(worker_id)

    if not is_integer(credential_generation) or credential_generation <= 0 or
         worker.credential_generation != credential_generation or not is_nil(worker.revoked_at) or
         worker.system_fencing_epoch != system_fencing_epoch do
      Repo.rollback(:worker_credential_stale)
    end

    worker
  end

  defp ensure_current_registration!(worker) do
    if worker.registered_credential_generation != worker.credential_generation,
      do: Repo.rollback(:worker_registration_required)

    :ok
  end

  defp fetch_current_run_and_job_for_update(run_id, worker_id) do
    candidate = Repo.get(Run, run_id) || Repo.rollback(:lease_lost)
    job = fetch_job_for_update(candidate.job_id)

    run =
      Repo.one(from(run in Run, where: run.id == ^run_id, lock: "FOR UPDATE")) ||
        Repo.rollback(:lease_lost)

    if run.worker_id != worker_id or run.status != :running or
         run.attempt_number != job.attempt_count do
      Repo.rollback(:lease_lost)
    end

    {run, job}
  end

  defp fetch_active_run_for_update(job) do
    Repo.one(
      from(run in Run,
        where:
          run.job_id == ^job.id and run.attempt_number == ^job.attempt_count and
            run.status == :running,
        lock: "FOR UPDATE"
      )
    ) || Repo.rollback(:run_not_found)
  end

  defp ensure_active_lease!(job, worker_id, lease_token, fencing_token, now) do
    SystemState.ensure_lease_epoch!(job.lease_system_fencing_epoch)

    cond do
      job.status != :running ->
        Repo.rollback(:lease_lost)

      job.assigned_worker_id != worker_id ->
        Repo.rollback(:lease_lost)

      job.lease_fencing_token != fencing_token ->
        Repo.rollback(:lease_lost)

      not Digest.secret_matches?(lease_token, job.lease_token_digest || "") ->
        Repo.rollback(:lease_lost)

      expired?(job.lease_expires_at, now) ->
        Repo.rollback(:lease_expired)

      true ->
        :ok
    end
  end

  defp renew_locked_job_and_run(job, run, lease_seconds, now) do
    lease_expires_at = DateTime.add(now, lease_seconds, :second)

    renewed_job =
      job
      |> Job.changeset(%{lease_expires_at: lease_expires_at})
      |> insert_or_update_or_rollback()

    run
    |> Run.changeset(%{heartbeat_at: now})
    |> insert_or_update_or_rollback()

    append_coordinator_run_event!(
      run,
      "lease.renewed",
      %{"lease_expires_at" => DateTime.to_iso8601(lease_expires_at)},
      now
    )

    renewed_job
  end

  defp run_completion_attrs(outcome, attrs, now) do
    %{
      status: outcome,
      finished_at: now,
      heartbeat_at: now,
      error: attr(attrs, :error),
      codex_thread_id: attr(attrs, :codex_thread_id),
      input_tokens: attr(attrs, :input_tokens),
      output_tokens: attr(attrs, :output_tokens),
      metadata: attr(attrs, :metadata)
    }
    |> Enum.reject(fn {_key, value} -> is_nil(value) end)
    |> Map.new()
  end

  defp lock_dependency_jobs!(job_id, prerequisite_id) do
    Job
    |> where([job], job.id in ^Enum.sort([job_id, prerequisite_id]))
    |> order_by([job], asc: job.id)
    |> lock("FOR UPDATE")
    |> Repo.all()

    :ok
  end

  # A cycle may span jobs whose endpoint row locks do not overlap. Serialize
  # the low-volume graph mutation itself so every recursive check sees all
  # previously committed edges. The transaction-scoped lock releases on both
  # commit and rollback, including a rejected cycle.
  defp lock_dependency_graph! do
    SQL.query!(
      Repo,
      "SELECT pg_advisory_xact_lock($1::bigint)",
      [@job_dependency_graph_advisory_lock]
    )

    :ok
  end

  defp job_dependency_cycle?(job_id) do
    result =
      SQL.query!(
        Repo,
        """
        WITH RECURSIVE reachable(id) AS (
          SELECT depends_on_job_id
          FROM job_dependencies
          WHERE job_id = $1::uuid
          UNION
          SELECT dependency.depends_on_job_id
          FROM job_dependencies dependency
          JOIN reachable ON dependency.job_id = reachable.id
        )
        SELECT EXISTS(SELECT 1 FROM reachable WHERE id = $1::uuid)
        """,
        [Ecto.UUID.dump!(job_id)]
      )

    result.rows == [[true]]
  end

  defp coordination_context_manifest!(job_id, now) do
    case CoordinationContext.worker_manifest(job_id, now) do
      {:ok, manifest} -> manifest
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp mark_messages_delivered!([], _now), do: []

  defp mark_messages_delivered!(messages, now) do
    message_ids = Enum.map(messages, & &1.id)

    Message
    |> where([message], message.id in ^message_ids and is_nil(message.delivered_at))
    |> Repo.update_all(set: [delivered_at: now])

    Enum.map(messages, fn message ->
      if is_nil(message.delivered_at), do: %{message | delivered_at: now}, else: message
    end)
  end

  defp existing_worker_message(run_id, client_message_id) do
    Repo.one(
      from(message in Message,
        where: message.run_id == ^run_id and message.client_message_id == ^client_message_id,
        lock: "FOR UPDATE"
      )
    )
  end

  defp existing_operator_message(client_message_id) do
    Repo.one(
      from(message in Message,
        where: is_nil(message.run_id) and message.client_message_id == ^client_message_id,
        lock: "FOR UPDATE"
      )
    )
  end

  defp recover_operator_message_retry(client_message_id, attrs, changeset) do
    case Repo.one(
           from(message in Message,
             where: is_nil(message.run_id) and message.client_message_id == ^client_message_id
           )
         ) do
      %Message{} = existing ->
        if same_operator_message?(existing, attrs),
          do: {:ok, existing},
          else: {:error, :message_idempotency_conflict}

      nil ->
        {:error, changeset}
    end
  end

  defp ensure_same_operator_message!(message, attrs) do
    unless same_operator_message?(message, attrs), do: Repo.rollback(:message_idempotency_conflict)
    :ok
  end

  defp same_operator_message?(message, attrs) do
    is_nil(message.run_id) and message.job_id == attrs.job_id and
      message.sender == attrs.sender and message.recipient == attrs.recipient and
      message.kind == attrs.kind and message.body == attrs.body and message.payload == attrs.payload
  end

  defp ensure_same_worker_message!(message, body, kind, recipient) do
    unless message.body == body and message.kind == kind and message.recipient == recipient do
      Repo.rollback(:message_idempotency_conflict)
    end

    :ok
  end

  defp operator_message_body(body) when is_binary(body) do
    body = String.trim(body)

    cond do
      body == "" or not String.valid?(body) or String.contains?(body, <<0>>) ->
        {:error, :invalid_coordination_message}

      byte_size(body) > @maximum_operator_message_bytes ->
        {:error, :invalid_coordination_message}

      not is_nil(SecretGuard.secret_material_path(body)) ->
        {:error, :secret_material}

      true ->
        {:ok, body}
    end
  end

  defp operator_message_body(_body), do: {:error, :invalid_coordination_message}

  defp insert_message_evidence!(message) do
    insert_audit!(%{
      actor: message.sender,
      action: "message.created",
      target_type: "message",
      target_id: message.id,
      metadata: %{
        "job_id" => message.job_id,
        "kind" => message.kind,
        "recipient" => message.recipient
      }
    })

    insert_outbox!(%{
      aggregate_type: "message",
      aggregate_id: message.id,
      topic: "coordination.messages",
      event_type: "message.created",
      idempotency_key: "message:#{message.id}:created",
      payload: %{
        "job_id" => message.job_id,
        "recipient" => message.recipient,
        "kind" => message.kind
      }
    })
  end

  defp maybe_insert_terminal_coordination_message!(job, run, worker_id, :succeeded) do
    message =
      %Message{}
      |> Message.changeset(%{
        job_id: job.id,
        run_id: run.id,
        sender: "worker:#{worker_id}",
        recipient: "next-agent",
        kind: :status,
        body: terminal_coordination_body(run),
        payload: terminal_coordination_payload(run)
      })
      |> insert_or_rollback()

    insert_message_evidence!(message)
  end

  defp maybe_insert_terminal_coordination_message!(_job, _run, _worker_id, _outcome), do: :ok

  defp terminal_coordination_body(run) do
    case run.metadata["final_response"] do
      response when is_binary(response) ->
        case String.trim(response) do
          "" -> default_terminal_coordination_body()
          trimmed -> "Automated Codex handoff:\n" <> String.slice(trimmed, 0, 1_900)
        end

      _response ->
        default_terminal_coordination_body()
    end
  end

  defp default_terminal_coordination_body do
    "Automated Codex worker completed this job; use its run and draft pull request as the handoff."
  end

  defp terminal_coordination_payload(run) do
    %{"source_run_id" => run.id, "head_sha" => run.metadata["head_sha"]}
    |> Enum.reject(fn {_key, value} -> is_nil(value) end)
    |> Map.new()
  end

  defp coordination_limit_option(opts) do
    case Keyword.get(opts, :limit, 50) do
      value when is_integer(value) and value in 1..@maximum_coordination_messages ->
        {:ok, value}

      _value ->
        {:error, :invalid_coordination_limit}
    end
  end

  defp coordination_after_option(opts) do
    case Keyword.get(opts, :after_message_id) do
      nil -> {:ok, nil}
      value -> cast_uuid(value, :invalid_coordination_cursor)
    end
  end

  defp worker_message_body(body) when is_binary(body) do
    body = String.trim(body)

    if body != "" and String.valid?(body) and not String.contains?(body, <<0>>) and
         byte_size(body) <= 8_000 do
      {:ok, body}
    else
      {:error, :invalid_coordination_message}
    end
  end

  defp worker_message_body(_body), do: {:error, :invalid_coordination_message}

  defp worker_message_kind(kind) when kind in @worker_message_kinds, do: {:ok, kind}
  defp worker_message_kind("coordination"), do: {:ok, :coordination}
  defp worker_message_kind("status"), do: {:ok, :status}
  defp worker_message_kind("question"), do: {:ok, :question}
  defp worker_message_kind("answer"), do: {:ok, :answer}
  defp worker_message_kind(_kind), do: {:error, :invalid_coordination_message}

  defp worker_message_recipient(recipient) when recipient in ["operator", "next-agent"],
    do: {:ok, recipient}

  defp worker_message_recipient(_recipient), do: {:error, :invalid_coordination_message}

  defp worker_message_id(value) when is_binary(value) do
    case Ecto.UUID.cast(value) do
      {:ok, id} -> {:ok, id}
      :error -> {:error, :invalid_coordination_message}
    end
  end

  defp worker_message_id(_value), do: {:error, :invalid_coordination_message}

  defp cast_unique_uuids(values) do
    Enum.reduce_while(values, {:ok, []}, fn value, {:ok, ids} ->
      case Ecto.UUID.cast(value) do
        {:ok, id} -> {:cont, {:ok, [id | ids]}}
        :error -> {:halt, {:error, :invalid_coordination_message_ids}}
      end
    end)
    |> case do
      {:ok, ids} ->
        ids = Enum.reverse(ids)

        if Enum.uniq(ids) == ids,
          do: {:ok, ids},
          else: {:error, :invalid_coordination_message_ids}

      error ->
        error
    end
  end

  defp cast_uuid(value, error) when is_binary(value) do
    case Ecto.UUID.cast(value) do
      {:ok, id} -> {:ok, id}
      :error -> {:error, error}
    end
  end

  defp cast_uuid(_value, error), do: {:error, error}

  defp insert_audit!(attrs) do
    %AuditEvent{}
    |> AuditEvent.changeset(attrs)
    |> Repo.insert!()
  end

  defp insert_outbox!(attrs) do
    %OutboxEvent{}
    |> OutboxEvent.changeset(attrs)
    |> Repo.insert!()
  end

  defp insert_or_rollback(changeset) do
    case Repo.insert(changeset) do
      {:ok, record} -> record
      {:error, invalid_changeset} -> Repo.rollback(invalid_changeset)
    end
  end

  defp insert_or_update_or_rollback(changeset) do
    case Repo.update(changeset) do
      {:ok, record} -> record
      {:error, invalid_changeset} -> Repo.rollback(invalid_changeset)
    end
  end

  defp transaction(fun) do
    case Repo.transaction(fun) do
      {:ok, {:error, reason}} -> {:error, reason}
      {:ok, result} -> {:ok, result}
      {:error, reason} -> {:error, reason}
    end
  end

  defp ensure_registration_matches_provisioning!(worker, attrs) do
    reported_capabilities = attr(attrs, :capabilities, [])

    matches? =
      attr(attrs, :name) == worker.name and
        attr(attrs, :platform) == worker.platform and
        attr(attrs, :max_concurrency) == worker.max_concurrency and
        Enum.sort(reported_capabilities) == Enum.sort(worker.capabilities)

    unless matches?, do: Repo.rollback(:worker_registration_mismatch)
    :ok
  end

  defp credential_lifecycle_actor(actor) when is_binary(actor) do
    if String.valid?(actor) do
      actor = String.trim(actor)

      if byte_size(actor) in 1..200 and
           Regex.match?(~r/\A[A-Za-z0-9][A-Za-z0-9@._:+\/-]{0,199}\z/, actor) and
           is_nil(SecretGuard.secret_material_path(actor)) do
        {:ok, actor}
      else
        {:error, :invalid_actor}
      end
    else
      {:error, :invalid_actor}
    end
  end

  defp credential_lifecycle_actor(_actor), do: {:error, :invalid_actor}

  defp approval_expiry!(nil, now), do: DateTime.add(now, @default_approval_ttl_seconds, :second)

  defp approval_expiry!(%DateTime{} = expires_at, now) do
    ttl_seconds = DateTime.diff(expires_at, now, :second)

    if ttl_seconds in 1..@maximum_approval_ttl_seconds do
      expires_at
    else
      Repo.rollback(:invalid_approval_expiry)
    end
  end

  defp approval_expiry!(_expires_at, _now), do: Repo.rollback(:invalid_approval_expiry)

  defp normalize_action(action) when action in [:merge, :deploy, :destructive, :secret_change],
    do: action

  defp normalize_action(action) when is_binary(action), do: ApprovalPolicy.required_action(action)
  defp normalize_action(_action), do: nil

  defp expired?(nil, _now), do: false
  defp expired?(expires_at, now), do: DateTime.compare(expires_at, now) in [:lt, :eq]

  defp validate_lease_owner(lease_owner) when is_binary(lease_owner) do
    if String.trim(lease_owner) == "", do: {:error, :invalid_lease_owner}, else: :ok
  end

  defp validate_lease_owner(_lease_owner), do: {:error, :invalid_lease_owner}

  defp positive_option(opts, key, default) do
    case Keyword.get(opts, key, default) do
      value when is_integer(value) and value > 0 -> {:ok, value}
      _value -> {:error, String.to_atom("invalid_#{key}")}
    end
  end

  defp bounded_integer_value(value, minimum, maximum)
       when is_integer(value) and value >= minimum and value <= maximum,
       do: {:ok, value}

  defp bounded_integer_value(_value, _minimum, _maximum),
    do: {:error, :invalid_bounded_integer}

  defp optional_datetime_option(opts, key) do
    case Keyword.fetch(opts, key) do
      :error -> {:ok, nil}
      {:ok, %DateTime{} = value} -> {:ok, value}
      {:ok, _value} -> {:error, String.to_atom("invalid_#{key}")}
    end
  end

  defp generate_lease_token do
    32
    |> :crypto.strong_rand_bytes()
    |> Base.url_encode64(padding: false)
  end

  defp put_default_attr(attrs, key, default) when is_map(attrs) do
    string_key = Atom.to_string(key)

    cond do
      Map.has_key?(attrs, key) ->
        if is_nil(Map.get(attrs, key)), do: Map.put(attrs, key, default), else: attrs

      Map.has_key?(attrs, string_key) ->
        if is_nil(Map.get(attrs, string_key)), do: Map.put(attrs, string_key, default), else: attrs

      Enum.all?(Map.keys(attrs), &is_binary/1) ->
        Map.put(attrs, string_key, default)

      true ->
        Map.put(attrs, key, default)
    end
  end

  defp bind_job_project!(attrs) when is_map(attrs) do
    work_item_id = job_scope_uuid!(attr(attrs, :work_item_id), :work_item_not_found)
    repository_id = job_scope_uuid!(attr(attrs, :repository_id), :repository_not_found)

    work_item =
      Repo.one(from(item in WorkItem, where: item.id == ^work_item_id, lock: "FOR KEY SHARE")) ||
        Repo.rollback(:work_item_not_found)

    repository =
      Repo.one(
        from(repository in Repository,
          where: repository.id == ^repository_id,
          lock: "FOR KEY SHARE"
        )
      ) || Repo.rollback(:repository_not_found)

    if work_item.project_id != repository.project_id,
      do: Repo.rollback(:job_project_mismatch)

    put_bound_attr(attrs, :project_id, work_item.project_id)
  end

  defp job_scope_uuid!(value, error) do
    case Ecto.UUID.cast(value) do
      {:ok, uuid} -> uuid
      :error -> Repo.rollback(error)
    end
  end

  defp put_bound_attr(attrs, key, value) do
    string_key = Atom.to_string(key)

    if Enum.all?(Map.keys(attrs), &is_binary/1) do
      Map.put(attrs, string_key, value)
    else
      attrs |> Map.delete(string_key) |> Map.put(key, value)
    end
  end

  defp attr(attrs, key, default \\ nil) when is_map(attrs) do
    Map.get(attrs, key, Map.get(attrs, Atom.to_string(key), default))
  end
end
