defmodule SymphonyElixir.ControlPlane.WorkerLifecycleMixTasksTest do
  use SymphonyElixir.DataCase, async: false

  alias Mix.Tasks.Symphony.Worker.Drain
  alias Mix.Tasks.Symphony.Worker.Provision
  alias Mix.Tasks.Symphony.Worker.Resume
  alias Mix.Tasks.Symphony.Worker.Revoke
  alias Mix.Tasks.Symphony.Worker.Rotate
  alias SymphonyElixir.ControlPlane
  alias SymphonyElixir.ControlPlane.AuditEvent
  alias SymphonyElixir.ControlPlane.Digest
  alias SymphonyElixir.ControlPlane.TaskRuntime
  alias SymphonyElixir.ControlPlane.Worker
  alias SymphonyElixir.ControlPlane.WorkerRepositoryScope

  setup do
    previous_shell = Mix.shell()
    Mix.shell(Mix.Shell.Process)
    on_exit(fn -> Mix.shell(previous_shell) end)
    :ok
  end

  test "credential-changing tasks require their explicit confirmation before startup or mutation" do
    worker_id = Ecto.UUID.generate()
    actor_args = ["--worker-id", worker_id, "--actor", "owner@example.test"]

    assert_raise Mix.Error, ~r/--confirm-secret-update is required/, fn ->
      Provision.run([])
    end

    assert_raise Mix.Error, ~r/--actor is required/, fn ->
      Provision.run(["--confirm-secret-update"])
    end

    secret_like_actor = "ghp_#{String.duplicate("A", 30)}"

    assert_raise Mix.Error, ~r/--actor must be a bounded trusted operator identifier/, fn ->
      Provision.run([
        "--actor",
        secret_like_actor,
        "--confirm-secret-update"
      ])
    end

    assert_raise Mix.Error, ~r/--confirm-revoke is required/, fn ->
      Revoke.run(actor_args)
    end

    assert_raise Mix.Error, ~r/--confirm-secret-update is required/, fn ->
      Rotate.run(actor_args)
    end

    assert Repo.aggregate(Worker, :count) == 0

    assert Repo.aggregate(
             from(event in AuditEvent, where: event.action == "worker.provisioned"),
             :count
           ) == 0
  end

  test "provision reports the pending-registration and explicit-resume requirement" do
    suffix = System.unique_integer([:positive])
    repository = provisioning_repository!(suffix)

    assert :ok =
             Provision.run([
               "--name",
               "pending-task-worker-#{suffix}",
               "--host",
               "pending-task-worker-#{suffix}.test",
               "--platform",
               "linux",
               "--capability",
               "test",
               "--repository-id",
               repository.id,
               "--actor",
               "owner@example.test",
               "--confirm-secret-update"
             ])

    assert_receive {:mix_shell, :info, [output]}
    decoded = Jason.decode!(output)
    assert decoded["credential"] =~ ~r/\Asymw_v1_[A-Za-z0-9_-]{64}\z/
    assert decoded["registrationRequired"]
    assert decoded["draining"]
    assert decoded["repositoryIds"] == [repository.id]
    assert decoded["warning"] =~ "exact registration succeeds"
    assert decoded["warning"] =~ "owner explicitly resumes"

    assert %Worker{
             status: :offline,
             draining: true,
             registered_credential_generation: nil
           } = Repo.get!(Worker, decoded["workerId"])

    assert Repo.get_by!(WorkerRepositoryScope,
             worker_id: decoded["workerId"],
             repository_id: repository.id
           )

    audit = Repo.get_by!(AuditEvent, action: "worker.provisioned")
    assert audit.actor == "owner@example.test"
    assert audit.target_type == "worker"
    assert audit.target_id == decoded["workerId"]
    assert audit.metadata["registration_required"]
    assert audit.metadata["draining"]
    assert audit.metadata["status"] == "offline"
    refute Map.has_key?(audit.metadata, "credential")
    refute Map.has_key?(audit.metadata, "credential_digest")
    refute inspect(audit.metadata) =~ decoded["credential"]
    refute inspect(audit.metadata) =~ Digest.secret_digest(decoded["credential"])
    assert length(String.split(output, decoded["credential"])) == 2
  end

  test "provisioning requires at least one explicit repository scope" do
    suffix = System.unique_integer([:positive])

    assert_raise Mix.Error, ~r/--repository-id is required/, fn ->
      Provision.run([
        "--name",
        "unscoped-task-worker-#{suffix}",
        "--host",
        "unscoped-task-worker-#{suffix}.test",
        "--platform",
        "linux",
        "--actor",
        "owner@example.test",
        "--confirm-secret-update"
      ])
    end

    assert Repo.aggregate(Worker, :count) == 0
  end

  test "worker and audit roll back together when audit metadata is rejected" do
    secret_like_name = "ghp_#{String.duplicate("B", 30)}"
    repository = provisioning_repository!(System.unique_integer([:positive]))

    assert {:error, %Ecto.Changeset{}} =
             SymphonyElixir.ControlPlane.Provision.create_worker(
               %{
                 name: secret_like_name,
                 host: "worker-audit-rollback.test",
                 platform: "linux",
                 capabilities: [],
                 repository_ids: [repository.id],
                 max_concurrency: 1,
                 metadata: %{}
               },
               "owner@example.test"
             )

    error =
      assert_raise Mix.Error, fn ->
        Provision.run([
          "--name",
          secret_like_name,
          "--host",
          "worker-audit-rollback.test",
          "--platform",
          "linux",
          "--repository-id",
          repository.id,
          "--actor",
          "owner@example.test",
          "--confirm-secret-update"
        ])
      end

    assert Exception.message(error) == "--name must be a bounded non-secret value"
    refute Exception.message(error) =~ secret_like_name
    assert Repo.aggregate(Worker, :count) == 0

    assert Repo.aggregate(
             from(event in AuditEvent, where: event.action == "worker.provisioned"),
             :count
           ) == 0
  end

  test "drain and resume tasks use the repo-only runtime and write audited state" do
    assert :ok = TaskRuntime.start_repo!()

    credential = "worker-lifecycle-task-#{String.duplicate("x", 48)}"

    {:ok, worker} =
      ControlPlane.register_worker(%{
        name: "worker-lifecycle-task-#{System.unique_integer([:positive])}",
        host: "worker-lifecycle-task.test",
        platform: "linux",
        status: :online,
        draining: false,
        registered_credential_generation: 1,
        capabilities: ["test"],
        max_concurrency: 1,
        credential: credential
      })

    actor_args = ["--worker-id", worker.id, "--actor", "owner@example.test"]

    assert_raise Mix.Error, ~r/--confirm-drain is required/, fn ->
      Drain.run(actor_args)
    end

    assert :ok = Drain.run(actor_args ++ ["--confirm-drain"])
    assert %Worker{draining: true} = Repo.get!(Worker, worker.id)

    assert_raise Mix.Error, ~r/--confirm-resume is required/, fn ->
      Resume.run(actor_args)
    end

    assert :ok = Resume.run(actor_args ++ ["--confirm-resume"])
    assert %Worker{draining: false} = Repo.get!(Worker, worker.id)

    assert Repo.get_by!(AuditEvent, action: "worker.draining_enabled").target_id == worker.id
    assert Repo.get_by!(AuditEvent, action: "worker.draining_disabled").target_id == worker.id
  end

  defp provisioning_repository!(suffix) do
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
end
