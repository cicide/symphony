defmodule Mix.Tasks.Symphony.Repository.Provision do
  @moduledoc """
  Adds one GitHub repository to an existing control-plane project.

      mix symphony.repository.provision --project-slug route-planner \
        --github-repository owner/route-planner-ios \
        --github-repository-id 123456789 --default-branch main \
        --actor owner --confirm-repository-config

  The task changes only local PostgreSQL configuration. It does not change a
  GitHub App installation or call a provider API.
  """

  use Mix.Task

  alias SymphonyElixir.ControlPlane.Provision
  alias SymphonyElixir.ControlPlane.TaskRuntime

  @maximum_github_repository_id 9_223_372_036_854_775_807
  @shortdoc "Add a GitHub repository to an existing project"
  @switches [
    project_slug: :string,
    github_repository: :string,
    github_repository_id: :integer,
    default_branch: :string,
    actor: :string,
    confirm_repository_config: :boolean
  ]

  @impl Mix.Task
  @spec run([String.t()]) :: :ok
  def run(args) do
    {opts, positional} = OptionParser.parse!(args, strict: @switches)

    if positional != [], do: Mix.raise("unexpected positional arguments")

    unless Keyword.get(opts, :confirm_repository_config, false),
      do: Mix.raise("--confirm-repository-config is required")

    project_slug = required!(opts, :project_slug)
    repository = required!(opts, :github_repository)
    github_repository_id = positive_integer_required!(opts, :github_repository_id)
    default_branch = Keyword.get(opts, :default_branch, "main")
    actor = required!(opts, :actor)

    TaskRuntime.start_repo!()

    repository_attrs = %{
      provider: :github,
      full_name: repository,
      github_repository_id: github_repository_id,
      clone_url: "https://github.com/#{repository}.git",
      default_branch: default_branch
    }

    case Provision.add_repository(project_slug, repository_attrs, actor) do
      {:ok, %{project: project, repository: stored_repository}} ->
        Mix.shell().info(
          Jason.encode!(%{
            projectId: project.id,
            projectSlug: project.slug,
            repositoryId: stored_repository.id,
            githubRepository: stored_repository.full_name,
            githubRepositoryId: stored_repository.github_repository_id,
            cloneUrl: stored_repository.clone_url,
            defaultBranch: stored_repository.default_branch
          })
        )

        :ok

      {:error, reason} ->
        Mix.raise("repository provisioning failed: #{safe_reason(reason)}")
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
      value -> value
    end
  end

  defp normalize(_value), do: nil

  defp positive_integer_required!(opts, key) do
    case Keyword.get(opts, key) do
      value when is_integer(value) and value in 1..@maximum_github_repository_id ->
        value

      _value ->
        Mix.raise("--#{String.replace(Atom.to_string(key), "_", "-")} must be a positive 64-bit integer")
    end
  end

  defp safe_reason(:invalid_actor), do: "invalid_actor"
  defp safe_reason(:invalid_default_branch), do: "invalid_default_branch"
  defp safe_reason(:invalid_github_repository), do: "invalid_github_repository"
  defp safe_reason(:invalid_github_repository_id), do: "invalid_github_repository_id"
  defp safe_reason(:invalid_project_slug), do: "invalid_project_slug"
  defp safe_reason(:project_not_found), do: "project_not_found"
  defp safe_reason(%Ecto.Changeset{}), do: "constraint_violation"
  defp safe_reason(_reason), do: "control_plane_error"
end
