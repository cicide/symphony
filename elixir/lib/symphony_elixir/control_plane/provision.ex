defmodule SymphonyElixir.ControlPlane.Provision do
  @moduledoc """
  Explicit operator provisioning helpers for projects, repositories, and worker
  credentials. These functions are never invoked by the scheduler.
  """

  import Ecto.Query

  alias SymphonyElixir.ControlPlane.AuditEvent
  alias SymphonyElixir.ControlPlane.Digest
  alias SymphonyElixir.ControlPlane.Job
  alias SymphonyElixir.ControlPlane.Project
  alias SymphonyElixir.ControlPlane.Repository
  alias SymphonyElixir.ControlPlane.SecretGuard
  alias SymphonyElixir.ControlPlane.SystemState
  alias SymphonyElixir.ControlPlane.Worker
  alias SymphonyElixir.ControlPlane.WorkerCredential
  alias SymphonyElixir.ControlPlane.WorkerRepositoryScope
  alias SymphonyElixir.Repo

  @maximum_github_repository_id 9_223_372_036_854_775_807
  @maximum_project_slug_bytes 100
  @maximum_repository_segment_bytes 100
  @maximum_default_branch_bytes 200
  @maximum_actor_bytes 200

  @type worker_result :: %{worker: Worker.t(), credential: String.t()}
  @type worker_repository_scope_operation :: :add | :remove
  @type worker_repository_scope_result :: %{
          worker: Worker.t(),
          repository: Repository.t(),
          operation: worker_repository_scope_operation()
        }
  @type provision_error ::
          Ecto.Changeset.t()
          | :invalid_actor
          | :invalid_default_branch
          | :invalid_github_repository
          | :invalid_github_repository_id
          | :invalid_project_configuration
          | :invalid_project_slug
          | :invalid_worker_configuration
          | :invalid_worker_repository_scope
          | :invalid_worker_repository_scope_change
          | :project_not_found
          | :repository_not_found
          | :worker_not_draining
          | :worker_not_found
          | :worker_repository_scope_active_jobs
          | :worker_repository_scope_already_exists
          | :worker_repository_scope_limit_reached
          | :worker_repository_scope_not_found

  @spec create_worker(map(), String.t()) ::
          {:ok, worker_result()} | {:error, provision_error()}
  def create_worker(attrs, actor) when is_map(attrs) do
    repository_ids = Map.get(attrs, :repository_ids, Map.get(attrs, "repository_ids", []))

    with {:ok, actor} <- operator_actor(actor),
         {:ok, repository_ids} <-
           WorkerRepositoryScope.normalize_repository_ids(repository_ids,
             allow_empty: false
           ) do
      credential = WorkerCredential.generate()

      pending_registration_attrs =
        attrs
        |> Map.put(:credential, credential)
        |> Map.put(:status, :offline)
        |> Map.put(:draining, true)
        |> Map.put(:registered_credential_generation, nil)

      Repo.transaction(fn ->
        system_fencing_epoch = SystemState.lock_current_epoch!()

        worker =
          %Worker{}
          |> Worker.changeset(Map.put(pending_registration_attrs, :system_fencing_epoch, system_fencing_epoch))
          |> insert_or_rollback()

        WorkerRepositoryScope.insert_all!(worker.id, repository_ids)

        %AuditEvent{}
        |> AuditEvent.changeset(%{
          actor: actor,
          action: "worker.provisioned",
          target_type: "worker",
          target_id: worker.id,
          metadata: %{
            "name" => worker.name,
            "host" => worker.host,
            "platform" => worker.platform,
            "capabilities" => worker.capabilities,
            "max_concurrency" => worker.max_concurrency,
            "repository_ids" => repository_ids,
            "status" => Atom.to_string(worker.status),
            "draining" => worker.draining,
            "registration_required" => true
          }
        })
        |> insert_or_rollback()

        %{worker: worker, credential: credential}
      end)
    end
  end

  def create_worker(_attrs, _actor), do: {:error, :invalid_worker_configuration}

  @doc """
  Adds or removes one exact repository authorization for an existing worker.

  The worker and repository are serialized against job claims and concurrent
  scope changes. The worker must already be draining and have no running job.
  Scope mutation and operator-attributed audit evidence commit atomically.
  """
  @spec change_worker_repository_scope(
          Ecto.UUID.t(),
          Ecto.UUID.t(),
          worker_repository_scope_operation(),
          String.t()
        ) :: {:ok, worker_repository_scope_result()} | {:error, provision_error()}
  def change_worker_repository_scope(worker_id, repository_id, operation, actor) do
    with {:ok, worker_id} <- scope_uuid(worker_id),
         {:ok, repository_id} <- scope_uuid(repository_id),
         {:ok, operation} <- scope_operation(operation),
         {:ok, actor} <- operator_actor(actor) do
      Repo.transaction(fn ->
        worker = lock_worker!(worker_id)
        ensure_worker_scope_change_allowed!(worker)
        repository = lock_repository!(repository_id)
        change_scope!(worker.id, repository.id, operation)
        audit_scope_change!(worker.id, repository.id, operation, actor)

        %{worker: worker, repository: repository, operation: operation}
      end)
    end
  end

  @spec create_project_repository(map(), map(), String.t()) ::
          {:ok, %{project: Project.t(), repository: Repository.t()}}
          | {:error, provision_error()}
  def create_project_repository(project_attrs, repository_attrs, actor)
      when is_map(project_attrs) and is_map(repository_attrs) do
    with {:ok, actor} <- operator_actor(actor),
         {:ok, project_slug} <- validate_project_slug(Map.get(project_attrs, :slug)),
         {:ok, repository_attrs} <- validate_repository_attrs(repository_attrs) do
      project_attrs = Map.put(project_attrs, :slug, project_slug)

      Repo.transaction(fn ->
        project =
          %Project{}
          |> Project.changeset(project_attrs)
          |> insert_or_rollback()

        repository =
          %Repository{}
          |> Repository.changeset(Map.put(repository_attrs, :project_id, project.id))
          |> insert_or_rollback()

        %AuditEvent{}
        |> AuditEvent.changeset(%{
          actor: actor,
          action: "project.provisioned",
          target_type: "project",
          target_id: project.id,
          metadata: %{
            "name" => project.name,
            "slug" => project.slug,
            "settings_digest" => Digest.sha256(project.settings),
            "repository_id" => repository.id,
            "repository_provider" => "github",
            "repository_full_name" => repository.full_name,
            "github_repository_id" => repository.github_repository_id,
            "repository_clone_url" => repository.clone_url,
            "repository_default_branch" => repository.default_branch
          }
        })
        |> insert_or_rollback()

        %{project: project, repository: repository}
      end)
    end
  end

  def create_project_repository(_project_attrs, _repository_attrs, _actor),
    do: {:error, :invalid_project_configuration}

  @doc """
  Adds one exact GitHub repository identity to an existing project and records
  the operator-attributed change in the same database transaction.

  This function is local PostgreSQL provisioning only. It does not call GitHub
  or change a GitHub App installation.
  """
  @spec add_repository(String.t(), map(), String.t()) ::
          {:ok, %{project: Project.t(), repository: Repository.t()}}
          | {:error, provision_error()}
  def add_repository(project_slug, repository_attrs, actor)
      when is_map(repository_attrs) do
    with {:ok, project_slug} <- validate_project_slug(project_slug),
         {:ok, repository_attrs} <- validate_repository_attrs(repository_attrs),
         {:ok, actor} <- operator_actor(actor) do
      Repo.transaction(fn ->
        project =
          Repo.one(
            from(project in Project,
              where: project.slug == ^project_slug,
              lock: "FOR UPDATE"
            )
          ) || Repo.rollback(:project_not_found)

        repository =
          %Repository{}
          |> Repository.changeset(Map.put(repository_attrs, :project_id, project.id))
          |> insert_or_rollback()

        %AuditEvent{}
        |> AuditEvent.changeset(%{
          actor: actor,
          action: "repository.provisioned",
          target_type: "repository",
          target_id: repository.id,
          metadata: %{
            "project_id" => project.id,
            "project_slug" => project.slug,
            "provider" => "github",
            "full_name" => repository.full_name,
            "github_repository_id" => repository.github_repository_id,
            "clone_url" => repository.clone_url,
            "default_branch" => repository.default_branch
          }
        })
        |> insert_or_rollback()

        %{project: project, repository: repository}
      end)
    end
  end

  def add_repository(_project_slug, _repository_attrs, _actor),
    do: {:error, :invalid_github_repository}

  @spec project_by_slug(String.t()) :: Project.t() | nil
  def project_by_slug(slug) when is_binary(slug) do
    Repo.one(from(project in Project, where: project.slug == ^slug))
  end

  defp scope_uuid(value) do
    case Ecto.UUID.cast(value) do
      {:ok, uuid} -> {:ok, uuid}
      :error -> {:error, :invalid_worker_repository_scope_change}
    end
  end

  defp scope_operation(operation) when operation in [:add, :remove], do: {:ok, operation}

  defp scope_operation(_operation),
    do: {:error, :invalid_worker_repository_scope_change}

  defp lock_worker!(worker_id) do
    Repo.one(from(worker in Worker, where: worker.id == ^worker_id, lock: "FOR UPDATE")) ||
      Repo.rollback(:worker_not_found)
  end

  defp ensure_worker_scope_change_allowed!(%Worker{draining: false}),
    do: Repo.rollback(:worker_not_draining)

  defp ensure_worker_scope_change_allowed!(worker) do
    running_job? =
      Repo.exists?(
        from(job in Job,
          where: job.assigned_worker_id == ^worker.id and job.status == :running
        )
      )

    if running_job?, do: Repo.rollback(:worker_repository_scope_active_jobs)
  end

  defp lock_repository!(repository_id) do
    Repo.one(
      from(repository in Repository,
        where: repository.id == ^repository_id,
        lock: "FOR UPDATE"
      )
    ) || Repo.rollback(:repository_not_found)
  end

  defp change_scope!(worker_id, repository_id, operation) do
    scope =
      Repo.one(
        from(scope in WorkerRepositoryScope,
          where:
            scope.worker_id == ^worker_id and
              scope.repository_id == ^repository_id,
          lock: "FOR UPDATE"
        )
      )

    apply_scope_change!(scope, worker_id, repository_id, operation)
  end

  defp apply_scope_change!(%WorkerRepositoryScope{}, _worker_id, _repository_id, :add),
    do: Repo.rollback(:worker_repository_scope_already_exists)

  defp apply_scope_change!(nil, worker_id, repository_id, :add) do
    scope_count =
      Repo.aggregate(
        from(scope in WorkerRepositoryScope, where: scope.worker_id == ^worker_id),
        :count
      )

    if scope_count >= WorkerRepositoryScope.maximum_repository_scopes(),
      do: Repo.rollback(:worker_repository_scope_limit_reached)

    %WorkerRepositoryScope{}
    |> WorkerRepositoryScope.changeset(%{
      worker_id: worker_id,
      repository_id: repository_id
    })
    |> insert_or_rollback()
  end

  defp apply_scope_change!(nil, _worker_id, _repository_id, :remove),
    do: Repo.rollback(:worker_repository_scope_not_found)

  defp apply_scope_change!(%WorkerRepositoryScope{} = scope, _worker_id, _repository_id, :remove) do
    case Repo.delete(scope) do
      {:ok, _scope} -> :ok
      {:error, invalid_changeset} -> Repo.rollback(invalid_changeset)
    end
  end

  defp audit_scope_change!(worker_id, repository_id, operation, actor) do
    %AuditEvent{}
    |> AuditEvent.changeset(%{
      actor: actor,
      action: "worker.repository_scope_#{scope_operation_past_tense(operation)}",
      target_type: "worker",
      target_id: worker_id,
      metadata: %{
        "operation" => Atom.to_string(operation),
        "repository_id" => repository_id
      }
    })
    |> insert_or_rollback()
  end

  defp scope_operation_past_tense(:add), do: "added"
  defp scope_operation_past_tense(:remove), do: "removed"

  defp validate_project_slug(slug) when is_binary(slug) do
    if String.valid?(slug) do
      slug = String.trim(slug)

      if byte_size(slug) in 1..@maximum_project_slug_bytes and
           Regex.match?(~r/\A[a-z0-9]+(?:-[a-z0-9]+)*\z/, slug) do
        {:ok, slug}
      else
        {:error, :invalid_project_slug}
      end
    else
      {:error, :invalid_project_slug}
    end
  end

  defp validate_project_slug(_slug), do: {:error, :invalid_project_slug}

  defp validate_repository_attrs(attrs) do
    full_name = Map.get(attrs, :full_name)
    clone_url = Map.get(attrs, :clone_url)
    default_branch = Map.get(attrs, :default_branch)
    github_repository_id = Map.get(attrs, :github_repository_id)

    with :ok <- validate_provider(Map.get(attrs, :provider)),
         {:ok, full_name} <- validate_github_repository(full_name),
         :ok <- validate_clone_url(clone_url, full_name),
         {:ok, github_repository_id} <- validate_github_repository_id(github_repository_id),
         {:ok, default_branch} <- validate_default_branch(default_branch) do
      {:ok,
       %{
         provider: :github,
         full_name: full_name,
         clone_url: clone_url,
         github_repository_id: github_repository_id,
         default_branch: default_branch,
         metadata: %{}
       }}
    end
  end

  defp validate_provider(:github), do: :ok
  defp validate_provider(_provider), do: {:error, :invalid_github_repository}

  defp validate_github_repository(full_name) when is_binary(full_name) do
    with true <- String.valid?(full_name),
         [owner, repository] <- String.split(full_name, "/", parts: 3),
         true <- valid_repository_segment?(owner),
         true <- valid_repository_segment?(repository),
         nil <- SecretGuard.secret_material_path(full_name) do
      {:ok, owner <> "/" <> repository}
    else
      _invalid -> {:error, :invalid_github_repository}
    end
  end

  defp validate_github_repository(_full_name), do: {:error, :invalid_github_repository}

  defp valid_repository_segment?(segment) do
    byte_size(segment) in 1..@maximum_repository_segment_bytes and
      segment not in [".", ".."] and
      Regex.match?(~r/\A[A-Za-z0-9_.-]+\z/, segment)
  end

  defp validate_clone_url(clone_url, full_name) do
    if clone_url == "https://github.com/#{full_name}.git",
      do: :ok,
      else: {:error, :invalid_github_repository}
  end

  defp validate_github_repository_id(repository_id)
       when is_integer(repository_id) and
              repository_id in 1..@maximum_github_repository_id,
       do: {:ok, repository_id}

  defp validate_github_repository_id(_repository_id),
    do: {:error, :invalid_github_repository_id}

  defp validate_default_branch(default_branch) when is_binary(default_branch) do
    if String.valid?(default_branch) and
         byte_size(default_branch) in 1..@maximum_default_branch_bytes and
         Regex.match?(~r/\A[A-Za-z0-9][A-Za-z0-9._\/-]*\z/, default_branch) and
         is_nil(SecretGuard.secret_material_path(default_branch)) and
         not String.contains?(default_branch, ["..", "//", "@{"]) and
         not String.ends_with?(default_branch, ["/", ".", ".lock"]) and
         default_branch
         |> String.split("/")
         |> Enum.all?(fn segment ->
           not String.starts_with?(segment, ".") and not String.ends_with?(segment, ".lock")
         end) do
      {:ok, default_branch}
    else
      {:error, :invalid_default_branch}
    end
  end

  defp validate_default_branch(_default_branch), do: {:error, :invalid_default_branch}

  @spec operator_actor(term()) :: {:ok, String.t()} | {:error, :invalid_actor}
  def operator_actor(actor) when is_binary(actor) do
    if String.valid?(actor) do
      actor = String.trim(actor)

      if byte_size(actor) in 1..@maximum_actor_bytes and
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

  def operator_actor(_actor), do: {:error, :invalid_actor}

  defp insert_or_rollback(changeset) do
    case Repo.insert(changeset) do
      {:ok, record} -> record
      {:error, invalid_changeset} -> Repo.rollback(invalid_changeset)
    end
  end
end
