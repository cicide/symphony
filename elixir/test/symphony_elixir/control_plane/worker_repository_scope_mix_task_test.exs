defmodule SymphonyElixir.ControlPlane.WorkerRepositoryScopeMixTaskTest do
  use SymphonyElixir.DataCase, async: false

  alias :"Elixir.Mix.Tasks.Symphony.Worker.Repository-scope", as: RepositoryScopeTask
  alias SymphonyElixir.ControlPlane
  alias SymphonyElixir.ControlPlane.AuditEvent
  alias SymphonyElixir.ControlPlane.Provision
  alias SymphonyElixir.ControlPlane.WorkerRepositoryScope

  setup do
    previous_shell = Mix.shell()
    Mix.shell(Mix.Shell.Process)
    on_exit(fn -> Mix.shell(previous_shell) end)
    :ok
  end

  test "task requires explicit confirmation, one operation, UUIDs, and a trusted actor" do
    assert Mix.Task.get("symphony.worker.repository-scope") == RepositoryScopeTask

    worker_id = Ecto.UUID.generate()
    repository_id = Ecto.UUID.generate()

    base_args = [
      "--add",
      "--worker-id",
      worker_id,
      "--repository-id",
      repository_id,
      "--actor",
      "owner@example.test"
    ]

    assert_raise Mix.Error, ~r/--confirm-worker-scope-change is required/, fn ->
      RepositoryScopeTask.run(base_args)
    end

    assert_raise Mix.Error, ~r/exactly one of --add or --remove is required/, fn ->
      RepositoryScopeTask.run([
        "--add",
        "--remove",
        "--confirm-worker-scope-change"
      ])
    end

    assert_raise Mix.Error, ~r/--worker-id must be a UUID/, fn ->
      RepositoryScopeTask.run([
        "--add",
        "--worker-id",
        "not-a-uuid",
        "--repository-id",
        repository_id,
        "--actor",
        "owner@example.test",
        "--confirm-worker-scope-change"
      ])
    end

    secret_like_actor = "ghp_#{String.duplicate("A", 30)}"

    assert_raise Mix.Error, ~r/--actor must be a bounded trusted operator identifier/, fn ->
      RepositoryScopeTask.run([
        "--add",
        "--worker-id",
        worker_id,
        "--repository-id",
        repository_id,
        "--actor",
        secret_like_actor,
        "--confirm-worker-scope-change"
      ])
    end

    assert scope_audit_count() == 0
  end

  test "task adds and removes a scope with atomic audit evidence and fixed repeat outcomes" do
    first_repository = provisioning_repository!()
    second_repository = provisioning_repository!()
    worker = provisioned_worker!([first_repository.id])
    actor = "owner@example.test"

    assert :ok =
             RepositoryScopeTask.run(task_args(:add, worker.id, second_repository.id, actor))

    assert_receive {:mix_shell, :info, [add_output]}

    assert Jason.decode!(add_output) == %{
             "operation" => "add",
             "repositoryId" => second_repository.id,
             "workerId" => worker.id
           }

    assert Repo.get_by!(WorkerRepositoryScope,
             worker_id: worker.id,
             repository_id: second_repository.id
           )

    assert %AuditEvent{
             actor: ^actor,
             target_type: "worker",
             target_id: worker_id,
             metadata: %{
               "operation" => "add",
               "repository_id" => repository_id
             }
           } = Repo.get_by!(AuditEvent, action: "worker.repository_scope_added")

    assert worker_id == worker.id
    assert repository_id == second_repository.id

    duplicate_error =
      assert_raise Mix.Error, fn ->
        RepositoryScopeTask.run(task_args(:add, worker.id, second_repository.id, actor))
      end

    assert Exception.message(duplicate_error) ==
             "worker repository scope change failed: worker_repository_scope_already_exists"

    refute Exception.message(duplicate_error) =~ worker.id
    refute Exception.message(duplicate_error) =~ second_repository.id
    assert scope_audit_count("worker.repository_scope_added") == 1

    assert :ok =
             RepositoryScopeTask.run(task_args(:remove, worker.id, second_repository.id, actor))

    assert_receive {:mix_shell, :info, [remove_output]}
    assert Jason.decode!(remove_output)["operation"] == "remove"

    refute Repo.get_by(WorkerRepositoryScope,
             worker_id: worker.id,
             repository_id: second_repository.id
           )

    assert %AuditEvent{
             actor: ^actor,
             target_id: ^worker_id,
             metadata: %{
               "operation" => "remove",
               "repository_id" => ^repository_id
             }
           } = Repo.get_by!(AuditEvent, action: "worker.repository_scope_removed")

    missing_error =
      assert_raise Mix.Error, fn ->
        RepositoryScopeTask.run(task_args(:remove, worker.id, second_repository.id, actor))
      end

    assert Exception.message(missing_error) ==
             "worker repository scope change failed: worker_repository_scope_not_found"

    refute Exception.message(missing_error) =~ worker.id
    refute Exception.message(missing_error) =~ second_repository.id
    assert scope_audit_count("worker.repository_scope_removed") == 1
  end

  test "scope changes require a draining worker with no running jobs" do
    repository = provisioning_repository!()
    added_repository = provisioning_repository!()
    worker = registered_worker!([repository.id])

    assert {:error, :worker_not_draining} =
             Provision.change_worker_repository_scope(
               worker.id,
               added_repository.id,
               :add,
               "owner@example.test"
             )

    work_item = work_item!(repository.project_id)

    assert {:ok, _job} =
             ControlPlane.enqueue_job(%{
               work_item_id: work_item.id,
               repository_id: repository.id,
               kind: :agent,
               payload: %{}
             })

    assert {:ok, _claim} =
             ControlPlane.claim_next_job(
               worker.id,
               worker.credential_generation,
               "worker/scope-change-test"
             )

    assert {:ok, _drained_worker} =
             ControlPlane.set_worker_draining(worker.id, true, "owner@example.test")

    assert {:error, :worker_repository_scope_active_jobs} =
             Provision.change_worker_repository_scope(
               worker.id,
               added_repository.id,
               :add,
               "owner@example.test"
             )

    refute Repo.get_by(WorkerRepositoryScope,
             worker_id: worker.id,
             repository_id: added_repository.id
           )

    assert scope_audit_count() == 0
  end

  test "missing identities and invalid domain input return fixed errors without audit" do
    repository = provisioning_repository!()
    worker = provisioned_worker!([repository.id])

    assert {:error, :repository_not_found} =
             Provision.change_worker_repository_scope(
               worker.id,
               Ecto.UUID.generate(),
               :add,
               "owner@example.test"
             )

    assert {:error, :worker_not_found} =
             Provision.change_worker_repository_scope(
               Ecto.UUID.generate(),
               repository.id,
               :add,
               "owner@example.test"
             )

    assert {:error, :invalid_worker_repository_scope_change} =
             Provision.change_worker_repository_scope(
               worker.id,
               repository.id,
               :replace,
               "owner@example.test"
             )

    assert {:error, :invalid_actor} =
             Provision.change_worker_repository_scope(
               worker.id,
               repository.id,
               :remove,
               "\n"
             )

    assert scope_audit_count() == 0
  end

  defp task_args(operation, worker_id, repository_id, actor) do
    [
      "--#{operation}",
      "--worker-id",
      worker_id,
      "--repository-id",
      repository_id,
      "--actor",
      actor,
      "--confirm-worker-scope-change"
    ]
  end

  defp provisioning_repository! do
    suffix = System.unique_integer([:positive])

    {:ok, project} =
      ControlPlane.create_project(%{
        name: "Worker scope #{suffix}",
        slug: "worker-scope-#{suffix}"
      })

    {:ok, repository} =
      ControlPlane.create_repository(%{
        project_id: project.id,
        provider: :github,
        full_name: "owner/worker-scope-#{suffix}",
        github_repository_id: suffix,
        clone_url: "https://github.com/owner/worker-scope-#{suffix}.git"
      })

    repository
  end

  defp provisioned_worker!(repository_ids) do
    suffix = System.unique_integer([:positive])

    {:ok, %{worker: worker}} =
      Provision.create_worker(
        %{
          name: "scope-task-worker-#{suffix}",
          host: "scope-task-worker-#{suffix}.test",
          platform: "linux",
          capabilities: ["test"],
          repository_ids: repository_ids,
          max_concurrency: 1,
          metadata: %{}
        },
        "owner@example.test"
      )

    worker
  end

  defp registered_worker!(repository_ids) do
    suffix = System.unique_integer([:positive])

    {:ok, worker} =
      ControlPlane.register_worker(%{
        name: "scope-running-worker-#{suffix}",
        host: "scope-running-worker-#{suffix}.test",
        platform: "linux",
        status: :online,
        draining: false,
        registered_credential_generation: 1,
        capabilities: ["test"],
        repository_ids: repository_ids,
        max_concurrency: 1,
        credential: "scope-running-worker-#{String.duplicate("x", 48)}-#{suffix}"
      })

    worker
  end

  defp work_item!(project_id) do
    suffix = System.unique_integer([:positive])

    {:ok, work_item} =
      ControlPlane.create_work_item(%{
        project_id: project_id,
        tracker_kind: :linear,
        external_id: "scope-change-#{suffix}",
        identifier: "SCOPE-#{suffix}",
        title: "Scope change active job",
        state: "Todo"
      })

    work_item
  end

  defp scope_audit_count do
    Repo.aggregate(
      from(event in AuditEvent,
        where:
          event.action in [
            "worker.repository_scope_added",
            "worker.repository_scope_removed"
          ]
      ),
      :count
    )
  end

  defp scope_audit_count(action) do
    Repo.aggregate(from(event in AuditEvent, where: event.action == ^action), :count)
  end
end
