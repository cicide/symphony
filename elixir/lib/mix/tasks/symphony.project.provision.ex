defmodule Mix.Tasks.Symphony.Project.Provision do
  @moduledoc """
  Creates one control-plane project and its first GitHub repository.

      mix symphony.project.provision --name RoutePlanner --slug route-planner \
        --github-repository owner/route-planner --github-repository-id 123456789 \
        --linear-project route-planner \
        --linear-sync --linear-state Todo --linear-label codex \
        --actor owner --confirm-project-config
  """

  use Mix.Task

  alias SymphonyElixir.ControlPlane.Capability
  alias SymphonyElixir.ControlPlane.Provision
  alias SymphonyElixir.ControlPlane.SecretGuard
  alias SymphonyElixir.ControlPlane.TaskRuntime

  @maximum_github_repository_id 9_223_372_036_854_775_807
  @maximum_name_bytes 255
  @maximum_linear_project_bytes 200
  @maximum_repeated_values 50
  @maximum_repeated_value_bytes 200
  @shortdoc "Provision a project and GitHub repository"
  @switches [
    name: :string,
    slug: :string,
    github_repository: :string,
    github_repository_id: :integer,
    default_branch: :string,
    linear_project: :string,
    linear_sync: :boolean,
    linear_state: [:keep, :string],
    linear_label: [:keep, :string],
    linear_capability: [:keep, :string],
    linear_network_access: :boolean,
    actor: :string,
    confirm_project_config: :boolean
  ]

  @impl Mix.Task
  @spec run([String.t()]) :: :ok
  def run(args) do
    {opts, positional} = OptionParser.parse!(args, strict: @switches)

    if positional != [] do
      Mix.raise("unexpected positional arguments")
    end

    unless Keyword.get(opts, :confirm_project_config, false),
      do: Mix.raise("--confirm-project-config is required")

    name = bounded_required!(opts, :name, @maximum_name_bytes)
    slug = required!(opts, :slug)
    repository = required!(opts, :github_repository)
    github_repository_id = positive_integer_required!(opts, :github_repository_id)
    linear_project = bounded_required!(opts, :linear_project, @maximum_linear_project_bytes)
    actor = trusted_actor!(opts)
    linear_sync_enabled = Keyword.get(opts, :linear_sync, false)
    linear_states = repeated_values!(opts, :linear_state)
    linear_labels = repeated_values!(opts, :linear_label)
    linear_capabilities = capabilities!(opts)

    if linear_sync_enabled and linear_states == [] do
      Mix.raise("--linear-sync requires at least one --linear-state dispatch gate")
    end

    project_attrs = %{
      name: name,
      slug: slug,
      settings: %{
        "linear_project_slug" => linear_project,
        "linear_sync" => %{
          "enabled" => linear_sync_enabled,
          "project_slug" => linear_project,
          "allowed_states" => linear_states,
          "allowed_labels" => linear_labels,
          "default_repository" => repository,
          "required_capabilities" => linear_capabilities,
          "network_access" => Keyword.get(opts, :linear_network_access, false)
        }
      }
    }

    repository_attrs = %{
      provider: :github,
      full_name: repository,
      github_repository_id: github_repository_id,
      clone_url: "https://github.com/#{repository}.git",
      default_branch: Keyword.get(opts, :default_branch, "main")
    }

    TaskRuntime.start_repo!()

    case Provision.create_project_repository(project_attrs, repository_attrs, actor) do
      {:ok, %{project: project, repository: stored_repository}} ->
        Jason.encode!(%{
          projectId: project.id,
          projectSlug: project.slug,
          repositoryId: stored_repository.id,
          githubRepository: stored_repository.full_name,
          githubRepositoryId: stored_repository.github_repository_id,
          cloneUrl: stored_repository.clone_url,
          defaultBranch: stored_repository.default_branch
        })
        |> Mix.shell().info()

        :ok

      {:error, reason} ->
        Mix.raise("project provisioning failed: #{safe_reason(reason)}")
    end
  end

  defp required!(opts, key) do
    case opts |> Keyword.get(key) |> normalize() do
      nil -> Mix.raise("--#{String.replace(Atom.to_string(key), "_", "-")} is required")
      value -> value
    end
  end

  defp normalize(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      normalized -> normalized
    end
  end

  defp normalize(_value), do: nil

  defp bounded_required!(opts, key, maximum_bytes) do
    value = required!(opts, key)

    if valid_bounded_value?(value, maximum_bytes) do
      value
    else
      Mix.raise("--#{option_name(key)} must be a bounded non-secret value")
    end
  end

  defp positive_integer_required!(opts, key) do
    case Keyword.get(opts, key) do
      value when is_integer(value) and value in 1..@maximum_github_repository_id ->
        value

      _value ->
        Mix.raise("--#{String.replace(Atom.to_string(key), "_", "-")} must be a positive 64-bit integer")
    end
  end

  defp trusted_actor!(opts) do
    actor = required!(opts, :actor)

    case Provision.operator_actor(actor) do
      {:ok, trusted_actor} -> trusted_actor
      {:error, :invalid_actor} -> Mix.raise("--actor must be a bounded trusted operator identifier")
    end
  end

  defp repeated_values!(opts, key) do
    raw_values = Keyword.get_values(opts, key)

    if length(raw_values) > @maximum_repeated_values do
      Mix.raise("--#{option_name(key)} exceeds the configured value limit")
    end

    values =
      raw_values
      |> Enum.map(&normalize/1)
      |> Enum.reject(&is_nil/1)

    if Enum.all?(values, &valid_bounded_value?(&1, @maximum_repeated_value_bytes)) do
      Enum.uniq(values)
    else
      Mix.raise("--#{option_name(key)} contains an invalid or secret-looking value")
    end
  end

  defp capabilities!(opts) do
    case Capability.normalize_list(
           Keyword.get_values(opts, :linear_capability),
           @maximum_repeated_values
         ) do
      {:ok, capabilities} ->
        capabilities

      {:error, :invalid_capabilities} ->
        Mix.raise("--linear-capability contains an invalid or secret-looking value")
    end
  end

  defp valid_bounded_value?(value, maximum_bytes) do
    String.valid?(value) and not String.contains?(value, <<0>>) and
      byte_size(value) in 1..maximum_bytes and is_nil(SecretGuard.secret_material_path(value))
  end

  defp option_name(key), do: String.replace(Atom.to_string(key), "_", "-")

  defp safe_reason(:invalid_actor), do: "invalid_actor"
  defp safe_reason(:invalid_default_branch), do: "invalid_default_branch"
  defp safe_reason(:invalid_github_repository), do: "invalid_github_repository"
  defp safe_reason(:invalid_github_repository_id), do: "invalid_github_repository_id"
  defp safe_reason(:invalid_project_configuration), do: "invalid_project_configuration"
  defp safe_reason(:invalid_project_slug), do: "invalid_project_slug"
  defp safe_reason(%Ecto.Changeset{}), do: "constraint_violation"
  defp safe_reason(_reason), do: "control_plane_error"
end
