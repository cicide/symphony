defmodule Mix.Tasks.Symphony.Worker.Provision do
  @moduledoc """
  Provisions one machine-local worker and prints its credential exactly once.

      mix symphony.worker.provision --name windows-routeplanner --host windows-development \
        --platform win32 --capability route-planner --capability windows \
        --repository-id 00000000-0000-0000-0000-000000000000 \
        --actor owner --confirm-secret-update

  Running this task creates a new secret and therefore requires the owner's
  explicit secret-update approval in the operating model.
  """

  use Mix.Task

  alias SymphonyElixir.ControlPlane.Capability
  alias SymphonyElixir.ControlPlane.Provision
  alias SymphonyElixir.ControlPlane.SecretGuard
  alias SymphonyElixir.ControlPlane.TaskRuntime

  @maximum_name_bytes 100
  @maximum_host_bytes 253
  @maximum_platform_bytes 50
  @maximum_capabilities 32
  @maximum_repository_scopes 100
  @maximum_concurrency 64
  @shortdoc "Provision a worker credential"
  @switches [
    name: :string,
    host: :string,
    platform: :string,
    capability: :keep,
    repository_id: :keep,
    max_concurrency: :integer,
    actor: :string,
    confirm_secret_update: :boolean
  ]

  @impl Mix.Task
  @spec run([String.t()]) :: :ok
  def run(args) do
    {opts, positional} = OptionParser.parse!(args, strict: @switches)

    if positional != [] do
      Mix.raise("unexpected positional arguments")
    end

    unless Keyword.get(opts, :confirm_secret_update, false) do
      Mix.raise("--confirm-secret-update is required")
    end

    actor = trusted_actor!(opts)
    repository_ids = repository_ids!(opts)

    attrs = %{
      name: bounded_required!(opts, :name, @maximum_name_bytes),
      host: bounded_required!(opts, :host, @maximum_host_bytes),
      platform: bounded_required!(opts, :platform, @maximum_platform_bytes),
      status: :offline,
      capabilities: capabilities!(opts),
      repository_ids: repository_ids,
      max_concurrency: max_concurrency!(opts),
      metadata: %{"provisioned_by" => "mix_task"}
    }

    TaskRuntime.start_repo!()

    case Provision.create_worker(attrs, actor) do
      {:ok, %{worker: worker, credential: credential}} ->
        Jason.encode!(%{
          workerId: worker.id,
          name: worker.name,
          credential: credential,
          repositoryIds: repository_ids,
          registrationRequired: true,
          draining: true,
          warning:
            "Store this credential in the dedicated worker account; it will not be shown again. The worker remains drained until exact registration succeeds and the owner explicitly resumes it."
        })
        |> Mix.shell().info()

        :ok

      {:error, reason} ->
        Mix.raise("worker provisioning failed: #{safe_reason(reason)}")
    end
  end

  defp required!(opts, key) do
    case opts |> Keyword.get(key) |> normalize() do
      nil -> Mix.raise("--#{String.replace(Atom.to_string(key), "_", "-")} is required")
      value -> value
    end
  end

  defp capabilities!(opts) do
    raw_capabilities = Keyword.get_values(opts, :capability)

    if length(raw_capabilities) > @maximum_capabilities,
      do: Mix.raise("--capability exceeds the configured value limit")

    case Capability.normalize_list(raw_capabilities, @maximum_capabilities) do
      {:ok, capabilities} -> Enum.sort(capabilities)
      {:error, :invalid_capabilities} -> Mix.raise("--capability contains an invalid or secret-looking value")
    end
  end

  defp bounded_required!(opts, key, maximum_bytes) do
    value = required!(opts, key)

    if String.valid?(value) and not String.contains?(value, <<0>>) and
         byte_size(value) in 1..maximum_bytes and
         is_nil(SecretGuard.secret_material_path(value)) do
      value
    else
      Mix.raise("--#{option_name(key)} must be a bounded non-secret value")
    end
  end

  defp repository_ids!(opts) do
    values = Keyword.get_values(opts, :repository_id)

    if values == [] or length(values) > @maximum_repository_scopes,
      do: Mix.raise("--repository-id is required and may be repeated up to #{@maximum_repository_scopes} times")

    repository_ids =
      Enum.map(values, fn value ->
        case value |> normalize() |> Ecto.UUID.cast() do
          {:ok, repository_id} -> repository_id
          :error -> Mix.raise("--repository-id must contain only UUIDs")
        end
      end)

    if Enum.uniq(repository_ids) == repository_ids,
      do: Enum.sort(repository_ids),
      else: Mix.raise("--repository-id must not contain duplicates")
  end

  defp max_concurrency!(opts) do
    case Keyword.get(opts, :max_concurrency, 1) do
      value when is_integer(value) and value in 1..@maximum_concurrency -> value
      _value -> Mix.raise("--max-concurrency must be between 1 and #{@maximum_concurrency}")
    end
  end

  defp trusted_actor!(opts) do
    actor = required!(opts, :actor)

    case Provision.operator_actor(actor) do
      {:ok, trusted_actor} -> trusted_actor
      {:error, :invalid_actor} -> Mix.raise("--actor must be a bounded trusted operator identifier")
    end
  end

  defp normalize(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      normalized -> normalized
    end
  end

  defp normalize(_value), do: nil

  defp option_name(key), do: String.replace(Atom.to_string(key), "_", "-")

  defp safe_reason(:invalid_actor), do: "invalid_actor"
  defp safe_reason(:invalid_worker_configuration), do: "invalid_worker_configuration"
  defp safe_reason(:invalid_worker_repository_scope), do: "invalid_worker_repository_scope"
  defp safe_reason(%Ecto.Changeset{}), do: "constraint_violation"
  defp safe_reason(_reason), do: "control_plane_error"
end
