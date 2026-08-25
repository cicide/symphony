defmodule SymphonyElixir.ControlPlane.Outbox do
  @moduledoc """
  Transactional claim, retry, and completion operations for integration outbox
  delivery. External calls occur outside database transactions.
  """

  import Ecto.Query

  alias SymphonyElixir.ControlPlane.OutboxEvent
  alias SymphonyElixir.ControlPlane.SystemState
  alias SymphonyElixir.Repo

  @default_lease_ms 90_000
  @default_dispatch_timeout_ms 360_000
  @minimum_lease_ms 50
  @maximum_lease_ms 120_000
  @maximum_dispatch_timeout_ms 600_000
  @max_attempts 10
  @max_stale_recoveries_per_claim 25

  @type child_event :: map()
  @type transaction_fun :: (-> term())

  @spec claim(String.t(), keyword()) :: {:ok, OutboxEvent.t()} | {:error, :empty | term()}
  def claim(worker_id, opts \\ [])

  @spec claim(String.t(), keyword()) :: {:ok, OutboxEvent.t()} | {:error, :empty | term()}
  def claim(worker_id, opts) when is_binary(worker_id) and is_list(opts) do
    with {:ok, lease_ms, dispatch_timeout_ms} <- delivery_limits(opts) do
      claim_with_limits(worker_id, lease_ms, dispatch_timeout_ms)
    end
  end

  def claim(_worker_id, _opts), do: {:error, :invalid_outbox_claim_options}

  @doc """
  Extends a processing claim's renewable lease without changing its immutable
  owner, acquisition timestamp, attempt number, or absolute dispatch deadline.
  An expired or reclaimed claim can never be revived.
  """
  @spec renew(OutboxEvent.t(), keyword()) :: :ok | {:error, term()}
  def renew(claimed_event, opts \\ [])

  @spec renew(OutboxEvent.t(), keyword()) :: :ok | {:error, term()}
  def renew(%OutboxEvent{} = claimed_event, opts) when is_list(opts) do
    with :ok <- validate_claim_identity(claimed_event),
         {:ok, lease_ms, _dispatch_timeout_ms} <- delivery_limits(opts) do
      renew_with_lease(claimed_event, lease_ms)
    end
  end

  def renew(_claimed_event, _opts), do: {:error, :invalid_outbox_claim}

  defp claim_with_limits(worker_id, lease_ms, dispatch_timeout_ms) do
    case Repo.transaction(fn ->
           claim_in_transaction(worker_id, lease_ms, dispatch_timeout_ms)
         end) do
      {:ok, {:claimed, event}} -> {:ok, event}
      {:ok, :empty} -> {:error, :empty}
      {:ok, :recovery_limit} -> {:error, :outbox_recovery_limit_reached}
      {:error, reason} -> {:error, reason}
    end
  end

  defp claim_in_transaction(worker_id, lease_ms, dispatch_timeout_ms) do
    system_fencing_epoch = SystemState.lock_provider_epoch!()
    now = SystemState.transaction_timestamp!()

    claim_next!(
      worker_id,
      now,
      DateTime.add(now, lease_ms, :millisecond),
      DateTime.add(now, dispatch_timeout_ms, :millisecond),
      system_fencing_epoch,
      0
    )
  end

  defp renew_with_lease(claimed_event, lease_ms) do
    case Repo.transaction(fn -> renew_in_transaction(claimed_event, lease_ms) end) do
      {:ok, :ok} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp renew_in_transaction(claimed_event, lease_ms) do
    SystemState.ensure_outbox_epoch!(claimed_event.lock_system_fencing_epoch)
    now = SystemState.transaction_timestamp!()
    renewed_until = renewed_until!(claimed_event, now, lease_ms)
    update_renewed_claim!(claimed_event, renewed_until, now)
  end

  defp renewed_until!(claimed_event, now, lease_ms) do
    case renewed_until(claimed_event, now, lease_ms) do
      {:ok, renewed_until} -> renewed_until
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp update_renewed_claim!(claimed_event, renewed_until, now) do
    query =
      claimed_event
      |> renewable_claim_identity_query()
      |> active_renewal_query(now)

    case Repo.update_all(query, set: [lock_expires_at: renewed_until, updated_at: now]) do
      {1, nil} -> :ok
      {0, nil} -> Repo.rollback(:outbox_claim_lost)
    end
  end

  defp renewable_claim_identity_query(claimed_event) do
    from(event in OutboxEvent,
      where:
        event.id == ^claimed_event.id and event.status == :processing and
          event.locked_by == ^claimed_event.locked_by and
          event.locked_at == ^claimed_event.locked_at and
          event.attempt_count == ^claimed_event.attempt_count and
          event.dispatch_deadline_at == ^claimed_event.dispatch_deadline_at and
          event.lock_system_fencing_epoch == ^claimed_event.lock_system_fencing_epoch
    )
  end

  defp active_renewal_query(query, now) do
    from(event in query,
      where: event.lock_expires_at > ^now and event.dispatch_deadline_at > ^now
    )
  end

  @spec complete(OutboxEvent.t()) :: :ok | {:error, term()}
  def complete(claimed_event), do: complete(claimed_event, [])

  @spec complete(OutboxEvent.t(), [child_event()]) :: :ok | {:error, term()}
  def complete(%OutboxEvent{} = claimed_event, children) when is_list(children) do
    complete_with(claimed_event, children, fn -> :ok end)
  end

  def complete(_claimed_event, _children), do: {:error, :invalid_outbox_claim}

  @doc """
  Completes an outbox event, inserts idempotent child events, and runs one local
  database mutation in the same transaction. The callback must not perform
  external I/O.
  """
  @spec complete_with(OutboxEvent.t(), [child_event()], transaction_fun()) ::
          :ok | {:error, term()}
  def complete_with(%OutboxEvent{} = claimed_event, children, transaction_fun)
      when is_list(children) and is_function(transaction_fun, 0) do
    case Repo.transaction(fn ->
           complete_in_transaction(claimed_event, children, transaction_fun)
         end) do
      {:ok, _event} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  def complete_with(_claimed_event, _children, _transaction_fun),
    do: {:error, :invalid_outbox_claim}

  defp complete_in_transaction(claimed_event, children, transaction_fun) do
    fetch_processing!(claimed_event)
    run_completion_transaction!(transaction_fun)
    Enum.each(children, &insert_idempotent_child!/1)

    event = fetch_processing!(claimed_event)
    now = SystemState.transaction_timestamp!()

    event
    |> OutboxEvent.changeset(%{
      status: :delivered,
      delivered_at: now,
      locked_by: nil,
      locked_at: nil,
      lock_expires_at: nil,
      dispatch_deadline_at: nil,
      lock_system_fencing_epoch: nil,
      last_error: nil
    })
    |> Repo.update!()
  end

  defp run_completion_transaction!(transaction_fun) do
    case transaction_fun.() do
      {:error, reason} -> Repo.rollback(reason)
      _result -> :ok
    end
  end

  @spec fail(OutboxEvent.t(), atom()) :: :ok | {:error, term()}
  def fail(%OutboxEvent{} = claimed_event, reason) when is_atom(reason) do
    case Repo.transaction(fn ->
           event = fetch_processing!(claimed_event, false)
           terminal = event.attempt_count >= @max_attempts
           delay_seconds = min(round(:math.pow(2, min(event.attempt_count, 8))), 300)
           now = SystemState.transaction_timestamp!()

           event
           |> OutboxEvent.changeset(%{
             status: if(terminal, do: :failed, else: :pending),
             available_at: DateTime.add(now, delay_seconds, :second),
             locked_by: nil,
             locked_at: nil,
             lock_expires_at: nil,
             dispatch_deadline_at: nil,
             lock_system_fencing_epoch: nil,
             last_error: Atom.to_string(reason)
           })
           |> Repo.update!()
         end) do
      {:ok, _event} -> :ok
      {:error, failure} -> {:error, failure}
    end
  end

  def fail(_claimed_event, _reason), do: {:error, :invalid_outbox_claim}

  defp claim_next!(
         worker_id,
         now,
         lease_expires_at,
         deadline,
         system_fencing_epoch,
         recovered_count
       ) do
    event =
      Repo.one(
        from(event in OutboxEvent,
          where:
            (event.status == :pending and event.available_at <= ^now) or
              (event.status == :processing and event.lock_expires_at <= ^now),
          order_by: [asc: event.available_at, asc: event.inserted_at],
          limit: 1,
          lock: "FOR UPDATE SKIP LOCKED"
        )
      )

    cond do
      is_nil(event) ->
        :empty

      event.attempt_count >= @max_attempts ->
        terminalize_abandoned!(event)

        if recovered_count + 1 >= @max_stale_recoveries_per_claim do
          :recovery_limit
        else
          claim_next!(
            worker_id,
            now,
            lease_expires_at,
            deadline,
            system_fencing_epoch,
            recovered_count + 1
          )
        end

      true ->
        claimed =
          event
          |> OutboxEvent.changeset(%{
            status: :processing,
            locked_by: worker_id,
            locked_at: now,
            lock_expires_at: lease_expires_at,
            dispatch_deadline_at: deadline,
            lock_system_fencing_epoch: system_fencing_epoch,
            attempt_count: event.attempt_count + 1,
            last_error: nil
          })
          |> Repo.update!()

        {:claimed, claimed}
    end
  end

  defp terminalize_abandoned!(event) do
    event
    |> OutboxEvent.changeset(%{
      status: :failed,
      locked_by: nil,
      locked_at: nil,
      lock_expires_at: nil,
      dispatch_deadline_at: nil,
      lock_system_fencing_epoch: nil,
      last_error: "outbox_claim_abandoned"
    })
    |> Repo.update!()
  end

  defp fetch_processing!(%OutboxEvent{} = claimed_event, require_active? \\ true) do
    ensure_valid_claim_identity!(claimed_event)
    SystemState.ensure_outbox_epoch!(claimed_event.lock_system_fencing_epoch)
    now = SystemState.transaction_timestamp!()

    query = claimed_event |> processing_claim_query() |> require_active_claim(require_active?, now)
    Repo.one(query) || Repo.rollback(:outbox_claim_lost)
  end

  defp ensure_valid_claim_identity!(claimed_event) do
    case validate_claim_identity(claimed_event) do
      :ok -> :ok
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp processing_claim_query(claimed_event) do
    from(event in OutboxEvent,
      where:
        event.id == ^claimed_event.id and event.status == :processing and
          event.locked_by == ^claimed_event.locked_by and
          event.locked_at == ^claimed_event.locked_at and
          event.attempt_count == ^claimed_event.attempt_count and
          event.dispatch_deadline_at == ^claimed_event.dispatch_deadline_at and
          event.lock_system_fencing_epoch == ^claimed_event.lock_system_fencing_epoch,
      lock: "FOR UPDATE"
    )
  end

  defp require_active_claim(query, true, now) do
    from(event in query,
      where: event.lock_expires_at > ^now and event.dispatch_deadline_at > ^now
    )
  end

  defp require_active_claim(query, false, _now), do: query

  defp validate_claim_identity(%OutboxEvent{} = claimed_event) do
    if valid_claim_fields?(claimed_event) and valid_claim_timestamps?(claimed_event),
      do: :ok,
      else: {:error, :invalid_outbox_claim}
  end

  defp valid_claim_fields?(claimed_event) do
    is_binary(claimed_event.locked_by) and
      positive_integer?(claimed_event.lock_system_fencing_epoch) and
      positive_integer?(claimed_event.attempt_count)
  end

  defp valid_claim_timestamps?(%OutboxEvent{
         locked_at: %DateTime{} = locked_at,
         lock_expires_at: %DateTime{} = lock_expires_at,
         dispatch_deadline_at: %DateTime{} = dispatch_deadline_at
       }) do
    DateTime.compare(locked_at, lock_expires_at) == :lt and
      DateTime.compare(lock_expires_at, dispatch_deadline_at) in [:lt, :eq]
  end

  defp valid_claim_timestamps?(_claimed_event), do: false

  defp positive_integer?(value), do: is_integer(value) and value > 0

  defp insert_idempotent_child!(attrs) do
    changeset = OutboxEvent.changeset(%OutboxEvent{}, attrs)
    candidate = Ecto.Changeset.apply_changes(changeset)

    case Repo.insert(changeset,
           on_conflict: :nothing,
           conflict_target: :idempotency_key
         ) do
      {:ok, _record} ->
        existing =
          Repo.get_by(OutboxEvent, idempotency_key: candidate.idempotency_key) ||
            Repo.rollback(:outbox_child_persistence_failed)

        unless same_child_semantics?(existing, candidate),
          do: Repo.rollback(:outbox_child_idempotency_conflict)

        :ok

      {:error, invalid_changeset} ->
        Repo.rollback(invalid_changeset)
    end
  end

  defp same_child_semantics?(existing, candidate) do
    existing.idempotency_key == candidate.idempotency_key and
      existing.aggregate_type == candidate.aggregate_type and
      existing.aggregate_id == candidate.aggregate_id and existing.topic == candidate.topic and
      existing.event_type == candidate.event_type and existing.payload == candidate.payload
  end

  defp renewed_until(claimed_event, now, lease_ms) do
    if DateTime.compare(now, claimed_event.dispatch_deadline_at) == :lt do
      requested = DateTime.add(now, lease_ms, :millisecond)

      {:ok,
       case DateTime.compare(requested, claimed_event.dispatch_deadline_at) do
         :gt -> claimed_event.dispatch_deadline_at
         _not_after_deadline -> requested
       end}
    else
      {:error, :outbox_dispatch_deadline_exceeded}
    end
  end

  defp delivery_limits(opts) do
    lease_ms = Keyword.get(opts, :lease_ms, @default_lease_ms)
    dispatch_timeout_ms = Keyword.get(opts, :dispatch_timeout_ms, @default_dispatch_timeout_ms)

    if is_integer(lease_ms) and lease_ms >= @minimum_lease_ms and
         lease_ms <= @maximum_lease_ms and is_integer(dispatch_timeout_ms) and
         dispatch_timeout_ms >= lease_ms and
         dispatch_timeout_ms <= @maximum_dispatch_timeout_ms do
      {:ok, lease_ms, dispatch_timeout_ms}
    else
      {:error, :invalid_outbox_claim_options}
    end
  end
end
