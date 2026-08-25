defmodule SymphonyElixir.ControlPlane.SystemState do
  @moduledoc """
  Singleton PostgreSQL authority for maintenance, provider dispatch, and the
  global worker/outbox fencing epoch.

  The process-level outbound-provider switch may deny a request before a
  database read. Every allowing decision still reads this row from PostgreSQL;
  no process-local cache may authorize a worker or provider call after an epoch
  transition.
  """

  use Ecto.Schema
  import Ecto.Changeset
  import Ecto.Query

  alias Ecto.Adapters.SQL
  alias SymphonyElixir.Repo

  @primary_key {:id, :integer, autogenerate: false}
  @timestamps_opts [type: :utc_datetime_usec]
  @singleton_id 1
  @runtime_advisory_lock 7_331_497_322_028_979_211
  # The longest privileged provider operation is capped at ten minutes. A
  # different runtime or an offline command must also allow a full minute for
  # process termination and network teardown after the last durable heartbeat.
  @runtime_quiescence_seconds 660
  @runtime_connection_options [
    :hostname,
    :endpoints,
    :socket_dir,
    :socket,
    :port,
    :database,
    :username,
    :password,
    :parameters,
    :timeout,
    :connect_timeout,
    :handshake_timeout,
    :ping_timeout,
    :ssl,
    :socket_options,
    :target_server_type,
    :prepare,
    :transactions,
    :types,
    :disconnect_on_error_codes
  ]
  @allow_test_clock_override Application.compile_env(
                               :symphony_elixir,
                               :allow_test_clock_override,
                               false
                             )

  schema "system_state" do
    field(:maintenance_mode, :boolean, default: true)
    field(:provider_writes_disabled, :boolean, default: true)
    field(:fencing_epoch, :integer)
    field(:recovery_required, :boolean, default: true)
    field(:recovery_started_epoch, :integer)
    field(:recovery_started_at, :utc_datetime_usec)
    field(:fencing_epoch_bumped_at, :utc_datetime_usec)
    field(:fencing_epoch_bumped_by, :string)
    field(:resumed_at, :utc_datetime_usec)
    field(:resumed_by, :string)
    field(:runtime_generation, :integer, default: 0)
    field(:runtime_instance_id, Ecto.UUID)
    field(:runtime_backend_pid, :integer)
    field(:runtime_started_at, :utc_datetime_usec)
    field(:runtime_heartbeat_at, :utc_datetime_usec)
    field(:runtime_stopped_at, :utc_datetime_usec)
    field(:runtime_clean_shutdown, :boolean, default: true)
    field(:migration_in_progress, :boolean, default: false)
    field(:migration_operation_id, Ecto.UUID)
    field(:migration_backend_pid, :integer)
    field(:migration_started_at, :utc_datetime_usec)

    timestamps()
  end

  @type t :: %__MODULE__{}
  @type gate_error ::
          :system_state_unavailable
          | :system_fencing_epoch_mismatch
          | :system_maintenance
          | :outbound_providers_disabled
          | :provider_writes_disabled
          | :system_recovery_required
          | :system_migration_in_progress
          | :system_state_runtime_lock_lost
          | :system_state_runtime_identity_lost

  @spec changeset(t(), map()) :: Ecto.Changeset.t()
  def changeset(system_state, attrs) do
    system_state
    |> cast(attrs, [
      :maintenance_mode,
      :provider_writes_disabled,
      :fencing_epoch,
      :recovery_required,
      :recovery_started_epoch,
      :recovery_started_at,
      :fencing_epoch_bumped_at,
      :fencing_epoch_bumped_by,
      :resumed_at,
      :resumed_by,
      :runtime_generation,
      :runtime_instance_id,
      :runtime_backend_pid,
      :runtime_started_at,
      :runtime_heartbeat_at,
      :runtime_stopped_at,
      :runtime_clean_shutdown,
      :migration_in_progress,
      :migration_operation_id,
      :migration_backend_pid,
      :migration_started_at
    ])
    |> validate_required([
      :maintenance_mode,
      :provider_writes_disabled,
      :fencing_epoch,
      :recovery_required,
      :recovery_started_epoch,
      :recovery_started_at,
      :runtime_generation,
      :runtime_clean_shutdown,
      :migration_in_progress
    ])
    |> validate_number(:fencing_epoch, greater_than: 0)
    |> validate_number(:recovery_started_epoch, greater_than_or_equal_to: 0)
    |> validate_number(:runtime_generation, greater_than_or_equal_to: 0)
    |> check_constraint(:id, name: :system_state_singleton_check)
    |> check_constraint(:fencing_epoch, name: :system_state_fencing_epoch_check)
    |> check_constraint(:recovery_started_epoch, name: :system_state_recovery_epoch_check)
    |> check_constraint(:maintenance_mode, name: :system_state_maintenance_provider_check)
    |> check_constraint(:recovery_required, name: :system_state_recovery_mode_check)
    |> check_constraint(:runtime_generation, name: :system_state_runtime_generation_check)
    |> check_constraint(:runtime_generation, name: :system_state_runtime_latch_check)
    |> check_constraint(:migration_in_progress, name: :system_state_migration_latch_check)
  end

  @spec fetch() :: {:ok, t()} | {:error, :system_state_unavailable}
  def fetch do
    case Repo.get(__MODULE__, @singleton_id) do
      %__MODULE__{} = state -> {:ok, state}
      nil -> {:error, :system_state_unavailable}
    end
  rescue
    _error in [DBConnection.ConnectionError, Postgrex.Error] ->
      {:error, :system_state_unavailable}
  end

  @spec startup_status(pos_integer() | nil) :: {:ok, t()} | {:error, gate_error()}
  def startup_status(expected_epoch) do
    with {:ok, state} <- fetch(),
         :ok <- match_expected_epoch(state, expected_epoch) do
      cond do
        state.migration_in_progress -> {:error, :system_migration_in_progress}
        state.recovery_required -> {:error, :system_recovery_required}
        state.maintenance_mode -> {:error, :system_maintenance}
        state.provider_writes_disabled -> {:error, :provider_writes_disabled}
        true -> {:ok, state}
      end
    end
  end

  @spec provider_calls_allowed() :: :ok | {:error, gate_error()}
  def provider_calls_allowed do
    with :ok <- outbound_provider_requests_allowed(),
         {:ok, state} <- fetch(),
         :ok <- match_expected_epoch(state, configured_expected_epoch()) do
      cond do
        state.migration_in_progress -> {:error, :system_migration_in_progress}
        state.recovery_required -> {:error, :system_recovery_required}
        state.maintenance_mode -> {:error, :system_maintenance}
        state.provider_writes_disabled -> {:error, :provider_writes_disabled}
        true -> runtime_authority_status(state)
      end
    end
  end

  @doc false
  @spec provider_request_allowed() :: :ok | {:error, gate_error()}
  def provider_request_allowed do
    with :ok <- outbound_provider_requests_allowed() do
      if Application.get_env(:symphony_elixir, :runtime_mode, :legacy) == :control_plane do
        provider_calls_allowed()
      else
        :ok
      end
    end
  end

  @spec outbound_providers_enabled?() :: boolean()
  def outbound_providers_enabled? do
    runtime_mode = Application.get_env(:symphony_elixir, :runtime_mode, :legacy)

    Application.get_env(
      :symphony_elixir,
      :outbound_providers_enabled,
      runtime_mode != :control_plane
    ) == true
  end

  @spec outbound_provider_status() :: :enabled | :disabled
  def outbound_provider_status do
    if outbound_providers_enabled?(), do: :enabled, else: :disabled
  end

  @spec worker_credential_allowed(integer()) :: :ok | {:error, gate_error() | :system_fencing_epoch_stale}
  def worker_credential_allowed(credential_epoch) do
    with {:ok, state} <- fetch(),
         :ok <- match_expected_epoch(state, configured_expected_epoch()) do
      cond do
        state.migration_in_progress -> {:error, :system_migration_in_progress}
        state.recovery_required -> {:error, :system_recovery_required}
        state.maintenance_mode -> {:error, :system_maintenance}
        credential_epoch != state.fencing_epoch -> {:error, :system_fencing_epoch_stale}
        true -> runtime_authority_status(state)
      end
    end
  end

  @doc false
  @spec lock_worker_epoch!() :: pos_integer() | no_return()
  def lock_worker_epoch! do
    state = fetch_locked!("FOR SHARE")
    ensure_expected_epoch!(state)

    cond do
      state.migration_in_progress ->
        Repo.rollback(:system_migration_in_progress)

      state.recovery_required ->
        Repo.rollback(:system_recovery_required)

      state.maintenance_mode ->
        Repo.rollback(:system_maintenance)

      true ->
        ensure_runtime_authority!(state)
        state.fencing_epoch
    end
  end

  @doc false
  @spec lock_current_epoch!() :: pos_integer() | no_return()
  def lock_current_epoch! do
    state = fetch_locked!("FOR SHARE")
    ensure_expected_epoch!(state)
    if state.migration_in_progress, do: Repo.rollback(:system_migration_in_progress)
    ensure_runtime_authority!(state)
    state.fencing_epoch
  end

  @doc false
  @spec lock_provider_epoch!() :: pos_integer() | no_return()
  def lock_provider_epoch! do
    state = fetch_locked!("FOR SHARE")
    ensure_expected_epoch!(state)

    cond do
      state.migration_in_progress ->
        Repo.rollback(:system_migration_in_progress)

      state.recovery_required ->
        Repo.rollback(:system_recovery_required)

      state.maintenance_mode ->
        Repo.rollback(:system_maintenance)

      state.provider_writes_disabled ->
        Repo.rollback(:provider_writes_disabled)

      true ->
        ensure_runtime_authority!(state)
        state.fencing_epoch
    end
  end

  @doc false
  @spec ensure_lease_epoch!(integer()) :: :ok | no_return()
  def ensure_lease_epoch!(lease_epoch) do
    current_epoch = lock_worker_epoch!()

    if lease_epoch != current_epoch, do: Repo.rollback(:system_fencing_epoch_stale)
    :ok
  end

  @doc false
  @spec ensure_outbox_epoch!(integer()) :: :ok | no_return()
  def ensure_outbox_epoch!(claim_epoch) do
    current_epoch = lock_provider_epoch!()

    if claim_epoch != current_epoch, do: Repo.rollback(:system_fencing_epoch_stale)
    :ok
  end

  @doc false
  @spec fetch_for_update!() :: t() | no_return()
  def fetch_for_update!, do: fetch_locked!("FOR UPDATE")

  @doc false
  @spec runtime_quiescence_seconds() :: pos_integer()
  def runtime_quiescence_seconds, do: @runtime_quiescence_seconds

  @doc false
  @spec runtime_advisory_lock_key() :: integer()
  def runtime_advisory_lock_key, do: @runtime_advisory_lock

  @doc false
  @spec start_runtime_lock_connection() :: GenServer.on_start()
  def start_runtime_lock_connection do
    options = Repo.config() |> Keyword.take(@runtime_connection_options) |> Keyword.put(:pool_size, 1)
    Postgrex.start_link(options)
  end

  @doc false
  @spec transaction_timestamp!() :: DateTime.t() | no_return()
  def transaction_timestamp!, do: transaction_timestamp!(nil)

  @spec transaction_timestamp!(DateTime.t() | nil) :: DateTime.t() | no_return()
  def transaction_timestamp!(%DateTime{} = test_now) do
    if @allow_test_clock_override do
      DateTime.truncate(test_now, :microsecond)
    else
      Repo.rollback(:test_clock_override_not_allowed)
    end
  end

  def transaction_timestamp!(nil) do
    unless Repo.in_transaction?(), do: raise("PostgreSQL transaction time requested outside a transaction")

    # Capture PostgreSQL's current statement time once inside the transaction.
    # Unlike a coordinator wall clock, this is authoritative for every lease
    # comparison and timestamp written by the mutation, while remaining fresh
    # after a transaction has waited for a database lock.
    case SQL.query(Repo, "SELECT statement_timestamp()", []) do
      {:ok, %{rows: [[%DateTime{} = now]]}} -> now
      {:error, _reason} -> Repo.rollback(:system_state_unavailable)
    end
  end

  def transaction_timestamp!(_invalid), do: Repo.rollback(:invalid_now)

  @doc false
  @spec acquire_offline_transaction_lock!() :: :ok | no_return()
  def acquire_offline_transaction_lock! do
    case SQL.query(Repo, "SELECT pg_try_advisory_xact_lock($1)", [@runtime_advisory_lock]) do
      {:ok, %{rows: [[true]]}} -> :ok
      {:ok, %{rows: [[false]]}} -> Repo.rollback(:control_plane_running)
      {:error, _reason} -> Repo.rollback(:system_state_unavailable)
    end
  end

  @doc false
  @spec ensure_offline_quiescent!(t()) :: :ok | no_return()
  def ensure_offline_quiescent!(%__MODULE__{} = state) do
    if state.migration_in_progress, do: Repo.rollback(:system_migration_in_progress)
    ensure_runtime_quiescent!(state)
  end

  @doc false
  @spec ensure_runtime_quiescent!(t()) :: :ok | no_return()
  def ensure_runtime_quiescent!(%__MODULE__{} = state) do
    cond do
      state.runtime_generation == 0 ->
        :ok

      state.runtime_clean_shutdown ->
        :ok

      not match?(%DateTime{}, state.runtime_heartbeat_at) ->
        Repo.rollback(:system_runtime_latch_invalid)

      DateTime.compare(
        transaction_timestamp!(),
        DateTime.add(state.runtime_heartbeat_at, @runtime_quiescence_seconds, :second)
      ) in [:eq, :gt] ->
        :ok

      true ->
        Repo.rollback(:runtime_quiescence_required)
    end
  end

  @doc false
  @spec begin_migration_operation(pos_integer()) ::
          {:ok, :bootstrap | Ecto.UUID.t()} | {:error, atom() | Ecto.Changeset.t()}
  def begin_migration_operation(backend_pid) when is_integer(backend_pid) and backend_pid > 0 do
    with {:ok, table_exists?} <- system_state_table_exists?() do
      begin_migration_operation(table_exists?, backend_pid)
    end
  end

  def begin_migration_operation(_backend_pid), do: {:error, :invalid_runtime_identity}

  @doc false
  @spec complete_migration_operation(:bootstrap | Ecto.UUID.t(), pos_integer()) ::
          :ok | {:error, atom() | Ecto.Changeset.t()}
  def complete_migration_operation(operation_id, backend_pid),
    do: complete_migration_operation(operation_id, backend_pid, Repo)

  @spec complete_migration_operation(:bootstrap | Ecto.UUID.t(), pos_integer(), term()) ::
          :ok | {:error, atom() | Ecto.Changeset.t()}
  def complete_migration_operation(:bootstrap, backend_pid, connection) do
    verify_runtime_lock(backend_pid, connection)
  end

  def complete_migration_operation(operation_id, backend_pid, connection)
      when is_binary(operation_id) and is_integer(backend_pid) and backend_pid > 0 do
    with {:ok, operation_id} <- Ecto.UUID.cast(operation_id),
         :ok <- verify_runtime_lock(backend_pid, connection),
         {:ok, _state} <-
           transaction(fn -> complete_migration_operation!(operation_id, backend_pid) end) do
      :ok
    else
      :error -> {:error, :invalid_migration_operation_id}
      {:error, _reason} = error -> error
    end
  end

  def complete_migration_operation(_operation_id, _backend_pid, _connection),
    do: {:error, :invalid_migration_operation_id}

  defp begin_migration_operation(false, _backend_pid), do: {:ok, :bootstrap}

  defp begin_migration_operation(true, backend_pid) do
    case Repo.transaction(fn -> begin_migration_operation!(backend_pid) end) do
      {:ok, operation_id} -> {:ok, operation_id}
      {:error, reason} -> {:error, reason}
    end
  end

  defp begin_migration_operation!(backend_pid) do
    state = fetch_for_update!()
    ensure_offline_quiescent!(state)
    operation_id = Ecto.UUID.generate()

    state
    |> changeset(%{
      migration_in_progress: true,
      migration_operation_id: operation_id,
      migration_backend_pid: backend_pid,
      migration_started_at: transaction_timestamp!()
    })
    |> update_or_rollback!()

    operation_id
  end

  defp complete_migration_operation!(operation_id, backend_pid) do
    state = fetch_for_update!()

    unless state.migration_in_progress and
             state.migration_operation_id == operation_id and
             state.migration_backend_pid == backend_pid do
      Repo.rollback(:system_migration_identity_lost)
    end

    state
    |> changeset(%{
      migration_in_progress: false,
      migration_operation_id: nil,
      migration_backend_pid: nil,
      migration_started_at: nil
    })
    |> update_or_rollback!()
  end

  @doc false
  @spec claim_runtime(Ecto.UUID.t(), pos_integer(), pos_integer() | nil) ::
          {:ok, t()} | {:error, atom()}
  def claim_runtime(runtime_instance_id, backend_pid, expected_epoch)
      when is_binary(runtime_instance_id) and is_integer(backend_pid) and backend_pid > 0 do
    case Ecto.UUID.cast(runtime_instance_id) do
      {:ok, runtime_instance_id} ->
        transaction(fn ->
          state = fetch_for_update!()
          ensure_startup_allowed!(state, expected_epoch)
          ensure_runtime_takeover_allowed!(state, runtime_instance_id)
          now = transaction_timestamp!()

          state
          |> changeset(%{
            runtime_generation: state.runtime_generation + 1,
            runtime_instance_id: runtime_instance_id,
            runtime_backend_pid: backend_pid,
            runtime_started_at: now,
            runtime_heartbeat_at: now,
            runtime_stopped_at: nil,
            runtime_clean_shutdown: false
          })
          |> update_or_rollback!()
        end)

      :error ->
        {:error, :invalid_runtime_instance_id}
    end
  end

  def claim_runtime(_runtime_instance_id, _backend_pid, _expected_epoch),
    do: {:error, :invalid_runtime_identity}

  @doc false
  @spec heartbeat_runtime(Ecto.UUID.t(), non_neg_integer(), pos_integer(), term()) ::
          :ok | {:error, atom()}
  def heartbeat_runtime(runtime_instance_id, runtime_generation, backend_pid, connection \\ Repo) do
    with :ok <- verify_runtime_lock(backend_pid, connection),
         {:ok, _state} <-
           transaction(fn ->
             state = fetch_for_update!()
             ensure_runtime_identity!(state, runtime_instance_id, runtime_generation, backend_pid)
             ensure_startup_allowed!(state, configured_expected_epoch())

             state
             |> changeset(%{runtime_heartbeat_at: transaction_timestamp!()})
             |> update_or_rollback!()
           end) do
      :ok
    end
  end

  @doc false
  @spec clean_shutdown_runtime(Ecto.UUID.t(), non_neg_integer(), pos_integer(), term()) ::
          :ok | {:error, atom()}
  def clean_shutdown_runtime(
        runtime_instance_id,
        runtime_generation,
        backend_pid,
        connection \\ Repo
      ) do
    with :ok <- verify_runtime_lock(backend_pid, connection),
         {:ok, _state} <-
           transaction(fn ->
             state = fetch_for_update!()
             ensure_runtime_identity!(state, runtime_instance_id, runtime_generation, backend_pid)
             now = transaction_timestamp!()

             state
             |> changeset(%{
               runtime_heartbeat_at: now,
               runtime_stopped_at: now,
               runtime_clean_shutdown: true
             })
             |> update_or_rollback!()
           end) do
      :ok
    end
  end

  @doc false
  @spec acquire_runtime_lock(DBConnection.conn() | Ecto.Repo.t()) ::
          {:ok, pos_integer()} | {:error, atom()}
  def acquire_runtime_lock(connection \\ Repo) do
    case runtime_query(connection, "SELECT pg_backend_pid(), pg_try_advisory_lock($1)", [
           @runtime_advisory_lock
         ]) do
      {:ok, %{rows: [[backend_pid, true]]}} when is_integer(backend_pid) and backend_pid > 0 ->
        {:ok, backend_pid}

      {:ok, %{rows: [[_backend_pid, false]]}} ->
        {:error, :control_plane_already_running}

      {:error, _reason} ->
        {:error, :system_state_unavailable}
    end
  end

  @doc false
  @spec verify_runtime_lock(pos_integer(), DBConnection.conn() | Ecto.Repo.t()) ::
          :ok | {:error, atom()}
  def verify_runtime_lock(expected_backend_pid, connection \\ Repo) do
    sql = """
    SELECT
      pg_backend_pid(),
      EXISTS (
        SELECT 1
        FROM pg_locks
        WHERE locktype = 'advisory'
          AND pid = pg_backend_pid()
          AND granted
          AND classid::bigint = (($1::bigint >> 32) & 4294967295)
          AND objid::bigint = ($1::bigint & 4294967295)
          AND objsubid = 1
      )
    """

    case runtime_query(connection, sql, [@runtime_advisory_lock]) do
      {:ok, %{rows: [[^expected_backend_pid, true]]}} ->
        :ok

      {:ok, %{rows: [[^expected_backend_pid, false]]}} ->
        {:error, :system_state_runtime_lock_lost}

      {:ok, %{rows: [[_different_backend_pid, _held]]}} ->
        {:error, :system_state_runtime_backend_changed}

      {:error, _reason} ->
        {:error, :system_state_unavailable}
    end
  end

  @doc false
  @spec release_runtime_lock(DBConnection.conn() | Ecto.Repo.t()) :: :ok | {:error, atom()}
  def release_runtime_lock(connection \\ Repo) do
    case runtime_query(connection, "SELECT pg_advisory_unlock($1)", [@runtime_advisory_lock]) do
      {:ok, %{rows: [[true]]}} -> :ok
      {:ok, %{rows: [[false]]}} -> {:error, :system_state_runtime_lock_lost}
      {:error, _reason} -> {:error, :system_state_unavailable}
    end
  end

  @doc false
  @spec runtime_lock_held_by_backend(pos_integer()) ::
          {:ok, boolean()} | {:error, :system_state_unavailable | :invalid_runtime_identity}
  def runtime_lock_held_by_backend(backend_pid)
      when is_integer(backend_pid) and backend_pid > 0 do
    sql = """
    SELECT EXISTS (
      SELECT 1
      FROM pg_locks
      WHERE locktype = 'advisory'
        AND pid = $2
        AND granted
        AND classid::bigint = (($1::bigint >> 32) & 4294967295)
        AND objid::bigint = ($1::bigint & 4294967295)
        AND objsubid = 1
    )
    """

    case SQL.query(Repo, sql, [@runtime_advisory_lock, backend_pid]) do
      {:ok, %{rows: [[held?]]}} when is_boolean(held?) -> {:ok, held?}
      {:error, _reason} -> {:error, :system_state_unavailable}
    end
  end

  def runtime_lock_held_by_backend(_backend_pid), do: {:error, :invalid_runtime_identity}

  @spec configured_expected_epoch() :: pos_integer() | nil
  def configured_expected_epoch do
    Application.get_env(:symphony_elixir, :expected_system_fencing_epoch)
  end

  defp outbound_provider_requests_allowed do
    if outbound_providers_enabled?(), do: :ok, else: {:error, :outbound_providers_disabled}
  end

  defp ensure_runtime_takeover_allowed!(state, runtime_instance_id) do
    cond do
      state.runtime_generation == 0 ->
        :ok

      state.runtime_clean_shutdown ->
        :ok

      state.runtime_instance_id == runtime_instance_id ->
        :ok

      not match?(%DateTime{}, state.runtime_heartbeat_at) ->
        Repo.rollback(:system_runtime_latch_invalid)

      DateTime.compare(
        transaction_timestamp!(),
        DateTime.add(state.runtime_heartbeat_at, @runtime_quiescence_seconds, :second)
      ) in [:eq, :gt] ->
        :ok

      true ->
        Repo.rollback(:runtime_quiescence_required)
    end
  end

  defp ensure_runtime_identity!(state, runtime_instance_id, runtime_generation, backend_pid) do
    unless state.runtime_instance_id == runtime_instance_id and
             state.runtime_generation == runtime_generation and
             state.runtime_backend_pid == backend_pid and not state.runtime_clean_shutdown do
      Repo.rollback(:system_state_runtime_identity_lost)
    end

    :ok
  end

  defp ensure_runtime_authority!(state) do
    case runtime_authority_status(state) do
      :ok -> :ok
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp runtime_authority_status(state) do
    case Application.get_env(:symphony_elixir, :runtime_mode, :legacy) do
      :control_plane -> control_plane_runtime_authority_status(state)
      _other_mode -> :ok
    end
  end

  defp control_plane_runtime_authority_status(state) do
    if runtime_identity_active?(state) do
      query_runtime_authority(state.runtime_backend_pid)
    else
      {:error, :system_state_runtime_identity_lost}
    end
  end

  defp runtime_identity_active?(state) do
    state.runtime_generation > 0 and not state.runtime_clean_shutdown and
      is_integer(state.runtime_backend_pid) and state.runtime_backend_pid > 0
  end

  defp query_runtime_authority(backend_pid) do
    sql = """
    SELECT EXISTS (
      SELECT 1
      FROM pg_locks
      WHERE locktype = 'advisory'
        AND pid = $2
        AND granted
        AND classid::bigint = (($1::bigint >> 32) & 4294967295)
        AND objid::bigint = ($1::bigint & 4294967295)
        AND objsubid = 1
    )
    """

    case SQL.query(Repo, sql, [@runtime_advisory_lock, backend_pid]) do
      {:ok, %{rows: [[true]]}} -> :ok
      {:ok, %{rows: [[false]]}} -> {:error, :system_state_runtime_lock_lost}
      {:error, _reason} -> {:error, :system_state_unavailable}
    end
  end

  defp ensure_startup_allowed!(state, expected_epoch) do
    case match_expected_epoch(state, expected_epoch) do
      :ok -> :ok
      {:error, reason} -> Repo.rollback(reason)
    end

    cond do
      state.migration_in_progress -> Repo.rollback(:system_migration_in_progress)
      state.recovery_required -> Repo.rollback(:system_recovery_required)
      state.maintenance_mode -> Repo.rollback(:system_maintenance)
      state.provider_writes_disabled -> Repo.rollback(:provider_writes_disabled)
      true -> :ok
    end
  end

  defp system_state_table_exists? do
    case SQL.query(Repo, "SELECT to_regclass('system_state') IS NOT NULL", []) do
      {:ok, %{rows: [[table_exists?]]}} when is_boolean(table_exists?) ->
        {:ok, table_exists?}

      {:error, _reason} ->
        {:error, :system_state_unavailable}
    end
  end

  defp transaction(fun) do
    case Repo.transaction(fun) do
      {:ok, result} -> {:ok, result}
      {:error, reason} -> {:error, reason}
    end
  end

  defp update_or_rollback!(changeset) do
    case Repo.update(changeset) do
      {:ok, state} -> state
      {:error, invalid_changeset} -> Repo.rollback(invalid_changeset)
    end
  end

  defp runtime_query(Repo, statement, parameters),
    do: SQL.query(Repo, statement, parameters)

  defp runtime_query(connection, statement, parameters),
    do: Postgrex.query(connection, statement, parameters)

  defp fetch_locked!("FOR SHARE") do
    Repo.one(from(state in __MODULE__, where: state.id == @singleton_id, lock: "FOR SHARE")) ||
      Repo.rollback(:system_state_unavailable)
  end

  defp fetch_locked!("FOR UPDATE") do
    Repo.one(from(state in __MODULE__, where: state.id == @singleton_id, lock: "FOR UPDATE")) ||
      Repo.rollback(:system_state_unavailable)
  end

  defp ensure_expected_epoch!(state) do
    case match_expected_epoch(state, configured_expected_epoch()) do
      :ok -> :ok
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp match_expected_epoch(_state, nil), do: :ok

  defp match_expected_epoch(%__MODULE__{fencing_epoch: epoch}, epoch)
       when is_integer(epoch) and epoch > 0,
       do: :ok

  defp match_expected_epoch(_state, _expected_epoch),
    do: {:error, :system_fencing_epoch_mismatch}
end
