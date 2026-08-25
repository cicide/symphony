defmodule SymphonyElixir.ControlPlane.Worker do
  @moduledoc """
  A Codex-capable machine registered with the coordinator.
  """

  use Ecto.Schema
  import Ecto.Changeset

  alias SymphonyElixir.ControlPlane.Capability
  alias SymphonyElixir.ControlPlane.Digest
  alias SymphonyElixir.ControlPlane.SecretGuard

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  @timestamps_opts [type: :utc_datetime_usec]

  schema "workers" do
    field(:name, :string)
    field(:host, :string)
    field(:platform, :string)
    field(:status, Ecto.Enum, values: [:online, :offline, :unhealthy], default: :offline)
    field(:capabilities, {:array, :string}, default: [])
    field(:max_concurrency, :integer, default: 1)
    field(:draining, :boolean, default: true)
    field(:last_heartbeat_at, :utc_datetime_usec)
    field(:credential, :string, virtual: true, redact: true)
    field(:credential_digest, :string, redact: true)
    field(:credential_generation, :integer, default: 1)
    field(:registered_credential_generation, :integer)
    field(:revoked_at, :utc_datetime_usec)
    field(:fencing_generation, :integer, default: 0)
    field(:system_fencing_epoch, :integer, default: 1)
    field(:metadata, :map, default: %{})

    has_many(:jobs, SymphonyElixir.ControlPlane.Job, foreign_key: :assigned_worker_id)
    has_many(:repository_scopes, SymphonyElixir.ControlPlane.WorkerRepositoryScope)
    has_many(:runs, SymphonyElixir.ControlPlane.Run)

    timestamps()
  end

  @type t :: %__MODULE__{}

  @spec changeset(t(), map()) :: Ecto.Changeset.t()
  def changeset(worker, attrs) do
    worker
    |> cast(attrs, [
      :name,
      :host,
      :platform,
      :status,
      :capabilities,
      :max_concurrency,
      :draining,
      :last_heartbeat_at,
      :credential,
      :credential_digest,
      :credential_generation,
      :registered_credential_generation,
      :revoked_at,
      :fencing_generation,
      :system_fencing_epoch,
      :metadata
    ])
    |> normalize_capabilities()
    |> digest_credential()
    |> validate_required([
      :name,
      :host,
      :platform,
      :status,
      :capabilities,
      :max_concurrency,
      :draining,
      :credential_digest,
      :credential_generation,
      :fencing_generation,
      :system_fencing_epoch,
      :metadata
    ])
    |> validate_number(:max_concurrency, greater_than: 0)
    |> validate_number(:credential_generation, greater_than: 0)
    |> validate_number(:registered_credential_generation, greater_than: 0)
    |> validate_number(:fencing_generation, greater_than_or_equal_to: 0)
    |> validate_number(:system_fencing_epoch, greater_than: 0)
    |> validate_registered_generation()
    |> validate_pending_registration_draining()
    |> validate_format(:credential_digest, ~r/^[a-f0-9]{64}$/)
    |> SecretGuard.validate_json(:metadata)
    |> unique_constraint(:name)
    |> unique_constraint(:credential_digest)
    |> check_constraint(:system_fencing_epoch, name: :workers_system_fencing_epoch_check)
  end

  defp normalize_capabilities(changeset) do
    case fetch_change(changeset, :capabilities) do
      {:ok, capabilities} ->
        case Capability.normalize_list(capabilities, 32) do
          {:ok, normalized} -> put_change(changeset, :capabilities, Enum.sort(normalized))
          {:error, :invalid_capabilities} -> add_error(changeset, :capabilities, "must contain valid capability names")
        end

      :error ->
        changeset
    end
  end

  defp digest_credential(changeset) do
    case get_change(changeset, :credential) do
      credential when is_binary(credential) and byte_size(credential) >= 32 ->
        changeset
        |> put_change(:credential_digest, Digest.secret_digest(credential))
        |> delete_change(:credential)

      credential when is_binary(credential) ->
        add_error(changeset, :credential, "must contain at least 32 bytes of entropy")

      nil ->
        changeset
    end
  end

  defp validate_registered_generation(changeset) do
    registered_generation = get_field(changeset, :registered_credential_generation)
    credential_generation = get_field(changeset, :credential_generation)

    if is_integer(registered_generation) and is_integer(credential_generation) and
         registered_generation > credential_generation do
      add_error(
        changeset,
        :registered_credential_generation,
        "cannot exceed the current credential generation"
      )
    else
      changeset
    end
  end

  defp validate_pending_registration_draining(changeset) do
    if is_nil(get_field(changeset, :registered_credential_generation)) and
         get_field(changeset, :draining) == false do
      add_error(changeset, :draining, "must remain enabled until worker registration succeeds")
    else
      changeset
    end
  end
end
