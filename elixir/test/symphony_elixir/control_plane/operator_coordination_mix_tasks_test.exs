defmodule SymphonyElixir.ControlPlane.OperatorCoordinationMixTasksTest do
  use SymphonyElixir.DataCase, async: false

  alias Mix.Tasks.Symphony.Job.AddDependency
  alias Mix.Tasks.Symphony.Job.Reconciliation.List, as: ListReconciliations
  alias Mix.Tasks.Symphony.Job.Reconciliation.Resolve, as: ResolveReconciliation
  alias Mix.Tasks.Symphony.Project.Provision, as: ProvisionProject
  alias Mix.Tasks.Symphony.Repository.Provision, as: ProvisionRepository
  alias SymphonyElixir.ControlPlane
  alias SymphonyElixir.ControlPlane.AuditEvent
  alias SymphonyElixir.ControlPlane.Digest
  alias SymphonyElixir.ControlPlane.Job
  alias SymphonyElixir.ControlPlane.JobDependency
  alias SymphonyElixir.ControlPlane.JobReconciliation
  alias SymphonyElixir.ControlPlane.Project
  alias SymphonyElixir.ControlPlane.Provision
  alias SymphonyElixir.ControlPlane.Repository

  setup do
    previous_shell = Mix.shell()
    Mix.shell(Mix.Shell.Process)
    on_exit(fn -> Mix.shell(previous_shell) end)
    :ok
  end

  test "initial project provisioning stores exact repository identity and atomic audit evidence" do
    suffix = System.unique_integer([:positive])
    slug = "route-planner-pilot-#{suffix}"
    full_name = "owner/route-planner-pilot-#{suffix}"
    repository_id = unique_repository_id()

    assert :ok =
             ProvisionProject.run(
               project_args("RoutePlanner Pilot #{suffix}", slug, full_name, repository_id) ++
                 [
                   "--linear-state",
                   "Todo",
                   "--linear-label",
                   "codex",
                   "--linear-capability",
                   "Route-Planner",
                   "--confirm-project-config"
                 ]
             )

    assert_receive {:mix_shell, :info, [output]}
    decoded = Jason.decode!(output)
    project = Repo.get!(Project, decoded["projectId"])
    repository = Repo.get!(Repository, decoded["repositoryId"])

    assert project.slug == slug
    assert repository.project_id == project.id
    assert repository.provider == :github
    assert repository.full_name == full_name
    assert repository.github_repository_id == repository_id
    assert repository.clone_url == "https://github.com/#{full_name}.git"
    assert repository.default_branch == "main"
    assert decoded["cloneUrl"] == repository.clone_url
    assert get_in(project.settings, ["linear_sync", "required_capabilities"]) == ["route-planner"]

    assert %AuditEvent{
             actor: "owner@example.test",
             action: "project.provisioned",
             target_type: "project",
             target_id: project_id,
             metadata: metadata
           } = Repo.get_by!(AuditEvent, action: "project.provisioned")

    assert project_id == project.id
    assert metadata["name"] == project.name
    assert metadata["slug"] == slug
    assert metadata["settings_digest"] == Digest.sha256(project.settings)
    assert metadata["repository_id"] == repository.id
    assert metadata["repository_full_name"] == full_name
    assert metadata["github_repository_id"] == repository_id
    assert metadata["repository_clone_url"] == repository.clone_url
    assert metadata["repository_default_branch"] == "main"
  end

  test "initial project provisioning requires confirmation and a bounded trusted actor" do
    suffix = System.unique_integer([:positive])
    slug = "confirmation-project-#{suffix}"
    full_name = "owner/confirmation-project-#{suffix}"
    repository_id = unique_repository_id()
    base_args = project_args("Confirmation Project", slug, full_name, repository_id)

    assert_raise Mix.Error, ~r/--confirm-project-config is required/, fn ->
      ProvisionProject.run(base_args)
    end

    args_without_actor =
      base_args
      |> Enum.chunk_every(2)
      |> Enum.reject(&match?(["--actor", _actor], &1))
      |> List.flatten()

    assert_raise Mix.Error, ~r/--actor is required/, fn ->
      ProvisionProject.run(args_without_actor ++ ["--confirm-project-config"])
    end

    secret_like_actor = "ghp_#{String.duplicate("C", 30)}"

    assert_raise Mix.Error, ~r/--actor must be a bounded trusted operator identifier/, fn ->
      ProvisionProject.run(
        project_args("Confirmation Project", slug, full_name, repository_id, secret_like_actor) ++
          ["--confirm-project-config"]
      )
    end

    assert_raise Mix.Error, ~r/--linear-capability contains an invalid/, fn ->
      ProvisionProject.run(
        base_args ++
          [
            "--linear-capability",
            "route-planner:ios",
            "--confirm-project-config"
          ]
      )
    end

    assert Repo.aggregate(Project, :count) == 0
    assert Repo.aggregate(Repository, :count) == 0
    assert Repo.aggregate(AuditEvent, :count) == 0
  end

  test "initial project and repository roll back together on sanitized audit rejection" do
    suffix = System.unique_integer([:positive])
    secret_like_name = "ghp_#{String.duplicate("D", 30)}"
    slug = "audit-rollback-#{suffix}"
    full_name = "owner/audit-rollback-#{suffix}"
    repository_id = unique_repository_id()

    assert {:error, %Ecto.Changeset{}} =
             Provision.create_project_repository(
               %{name: secret_like_name, slug: slug, settings: %{}},
               repository_attrs(full_name, repository_id),
               "owner@example.test"
             )

    error =
      assert_raise Mix.Error, fn ->
        ProvisionProject.run(
          project_args(secret_like_name, slug, full_name, repository_id) ++
            ["--confirm-project-config"]
        )
      end

    assert Exception.message(error) == "--name must be a bounded non-secret value"
    refute Exception.message(error) =~ secret_like_name
    assert Repo.aggregate(Project, :count) == 0
    assert Repo.aggregate(Repository, :count) == 0
    assert Repo.aggregate(AuditEvent, :count) == 0
  end

  test "repository provisioning adds an exact GitHub identity and audit evidence" do
    project = create_project()
    suffix = System.unique_integer([:positive])
    full_name = "owner/route-planner-ios-#{suffix}"
    repository_id = unique_repository_id()

    assert :ok =
             ProvisionRepository.run([
               "--project-slug",
               project.slug,
               "--github-repository",
               full_name,
               "--github-repository-id",
               Integer.to_string(repository_id),
               "--default-branch",
               "codex/pilot",
               "--actor",
               "owner@example.test",
               "--confirm-repository-config"
             ])

    assert_receive {:mix_shell, :info, [output]}
    decoded = Jason.decode!(output)

    assert %Repository{
             project_id: project_id,
             provider: :github,
             full_name: ^full_name,
             github_repository_id: ^repository_id,
             clone_url: clone_url,
             default_branch: "codex/pilot",
             metadata: %{}
           } = Repo.get!(Repository, decoded["repositoryId"])

    assert project_id == project.id
    assert clone_url == "https://github.com/#{full_name}.git"
    assert decoded["cloneUrl"] == clone_url

    assert %AuditEvent{
             actor: "owner@example.test",
             action: "repository.provisioned",
             target_type: "repository",
             target_id: target_id,
             metadata: metadata
           } = Repo.get_by!(AuditEvent, action: "repository.provisioned")

    assert target_id == decoded["repositoryId"]
    assert metadata["project_id"] == project.id
    assert metadata["project_slug"] == project.slug
    assert metadata["full_name"] == full_name
    assert metadata["github_repository_id"] == repository_id
    assert metadata["clone_url"] == clone_url
    assert metadata["default_branch"] == "codex/pilot"
  end

  test "repository provisioning requires confirmation and returns sanitized fixed failures" do
    project = create_project()
    repository_id = unique_repository_id()
    base_args = repository_args(project.slug, "owner/route-planner-#{repository_id}", repository_id)

    assert_raise Mix.Error, ~r/--confirm-repository-config is required/, fn ->
      ProvisionRepository.run(base_args)
    end

    assert Repo.aggregate(Repository, :count) == 0
    assert Repo.aggregate(AuditEvent, :count) == 0

    secret_like_repository = "x-access-token:ghp_not_a_real_token@github.com/owner/repository"

    error =
      assert_raise Mix.Error, fn ->
        ProvisionRepository.run(
          repository_args(project.slug, secret_like_repository, repository_id) ++
            ["--confirm-repository-config"]
        )
      end

    assert Exception.message(error) == "repository provisioning failed: invalid_github_repository"
    refute Exception.message(error) =~ secret_like_repository
    assert Repo.aggregate(Repository, :count) == 0
    assert Repo.aggregate(AuditEvent, :count) == 0
  end

  test "repository provisioning rejects alternate clone URLs, invalid refs, and reused identities" do
    project = create_project()
    repository_id = unique_repository_id()
    full_name = "owner/repository-#{repository_id}"

    assert {:error, :invalid_github_repository} =
             Provision.add_repository(
               project.slug,
               %{
                 provider: :github,
                 full_name: full_name,
                 github_repository_id: repository_id,
                 clone_url: "https://example.test/#{full_name}.git",
                 default_branch: "main"
               },
               "owner"
             )

    invalid_ref_error =
      assert_raise Mix.Error, fn ->
        ProvisionRepository.run(
          repository_args(project.slug, full_name, repository_id) ++
            ["--default-branch", "refs//heads/main", "--confirm-repository-config"]
        )
      end

    assert Exception.message(invalid_ref_error) ==
             "repository provisioning failed: invalid_default_branch"

    assert :ok =
             ProvisionRepository.run(
               repository_args(project.slug, full_name, repository_id) ++
                 ["--confirm-repository-config"]
             )

    assert_receive {:mix_shell, :info, [_output]}

    reused_id_error =
      assert_raise Mix.Error, fn ->
        ProvisionRepository.run(
          repository_args(project.slug, "owner/other-#{repository_id}", repository_id) ++
            ["--confirm-repository-config"]
        )
      end

    assert Exception.message(reused_id_error) == "repository provisioning failed: constraint_violation"
    assert Repo.aggregate(Repository, :count) == 1
    assert Repo.aggregate(from(audit in AuditEvent, where: audit.action == "repository.provisioned"), :count) == 1
  end

  test "repository provisioning rejects every bounded identity input before persistence" do
    project = create_project()
    repository_id = unique_repository_id()
    full_name = "owner/bounded-#{repository_id}"
    valid_attrs = repository_attrs(full_name, repository_id)

    assert {:error, :invalid_project_slug} =
             Provision.add_repository(String.duplicate("a", 101), valid_attrs, "owner")

    assert {:error, :invalid_github_repository} =
             Provision.add_repository(
               project.slug,
               repository_attrs("owner/#{String.duplicate("r", 101)}", repository_id),
               "owner"
             )

    assert {:error, :invalid_github_repository_id} =
             Provision.add_repository(
               project.slug,
               repository_attrs(full_name, 9_223_372_036_854_775_808),
               "owner"
             )

    assert {:error, :invalid_default_branch} =
             Provision.add_repository(
               project.slug,
               %{valid_attrs | default_branch: String.duplicate("m", 201)},
               "owner"
             )

    assert {:error, :invalid_actor} =
             Provision.add_repository(project.slug, valid_attrs, String.duplicate("a", 201))

    id_error =
      assert_raise Mix.Error, fn ->
        ProvisionRepository.run(repository_args(project.slug, full_name, 0) ++ ["--confirm-repository-config"])
      end

    assert Exception.message(id_error) ==
             "--github-repository-id must be a positive 64-bit integer"

    assert Repo.aggregate(Repository, :count) == 0
    assert Repo.aggregate(AuditEvent, :count) == 0
  end

  test "dependency task adds a cross-project edge and audit evidence" do
    dependent = create_job_graph()
    prerequisite = create_job_graph()

    assert dependent.project.id != prerequisite.project.id

    assert :ok =
             AddDependency.run([
               "--job-id",
               dependent.job.id,
               "--depends-on-job-id",
               prerequisite.job.id,
               "--actor",
               "owner@example.test",
               "--confirm-dependency"
             ])

    assert_receive {:mix_shell, :info, [output]}
    decoded = Jason.decode!(output)

    assert %JobDependency{
             job_id: dependent_job_id,
             depends_on_job_id: prerequisite_job_id
           } = Repo.get!(JobDependency, decoded["dependencyId"])

    assert dependent_job_id == dependent.job.id
    assert prerequisite_job_id == prerequisite.job.id

    assert %AuditEvent{
             actor: "owner@example.test",
             action: "job.dependency_added",
             target_type: "job_dependency",
             target_id: target_id,
             metadata: metadata
           } = Repo.get_by!(AuditEvent, action: "job.dependency_added")

    assert target_id == decoded["dependencyId"]

    assert metadata == %{
             "job_id" => dependent.job.id,
             "depends_on_job_id" => prerequisite.job.id
           }
  end

  test "dependency task requires confirmation and cycle rejection leaves no second edge or audit" do
    first = create_job_graph()
    second = create_job_graph()
    base_args = dependency_args(second.job.id, first.job.id)

    assert_raise Mix.Error, ~r/--confirm-dependency is required/, fn ->
      AddDependency.run(base_args)
    end

    assert Repo.aggregate(JobDependency, :count) == 0
    assert dependency_audit_count() == 0

    assert :ok = AddDependency.run(base_args ++ ["--confirm-dependency"])
    assert_receive {:mix_shell, :info, [_output]}

    cycle_error =
      assert_raise Mix.Error, fn ->
        AddDependency.run(dependency_args(first.job.id, second.job.id) ++ ["--confirm-dependency"])
      end

    assert Exception.message(cycle_error) == "job dependency addition failed: job_dependency_cycle"
    assert Repo.aggregate(JobDependency, :count) == 1
    assert dependency_audit_count() == 1
  end

  test "dependency task rejects malformed IDs and invalid actors without leaking input" do
    graph = create_job_graph()

    assert_raise Mix.Error, ~r/--job-id must be a UUID/, fn ->
      AddDependency.run([
        "--job-id",
        "not-a-job",
        "--depends-on-job-id",
        graph.job.id,
        "--actor",
        "owner",
        "--confirm-dependency"
      ])
    end

    secret_like_actor = "ghp_#{String.duplicate("A", 30)}"

    error =
      assert_raise Mix.Error, fn ->
        AddDependency.run(
          dependency_args(Ecto.UUID.generate(), graph.job.id, secret_like_actor) ++
            ["--confirm-dependency"]
        )
      end

    assert Exception.message(error) == "job dependency addition failed: invalid_actor"
    refute Exception.message(error) =~ secret_like_actor
    assert Repo.aggregate(JobDependency, :count) == 0
    assert dependency_audit_count() == 0
  end

  test "reconciliation list is bounded and read-only" do
    graph = create_job_graph()

    graph.job
    |> Job.changeset(%{
      status: :reconciliation_required,
      last_error: "lease_expired_reconciliation_required"
    })
    |> Repo.update!()

    assert :ok = ListReconciliations.run(["--limit", "10", "--offset", "0"])
    assert_receive {:mix_shell, :info, [output]}

    decoded = Jason.decode!(output)
    assert decoded["total"] == 1
    assert decoded["limit"] == 10
    assert decoded["offset"] == 0
    assert decoded["listedCount"] == 1
    assert decoded["drainMode"] == "repeat_offset_zero"
    assert decoded["operatorInstruction"] =~ "Never increment offset"
    assert decoded["operatorInstruction"] =~ "empty jobs array"

    assert [listed] = decoded["jobs"]
    assert listed["id"] == graph.job.id
    assert listed["repository"] == graph.repository.full_name
    assert listed["reason"] == "lease_expired_reconciliation_required"
    assert Repo.get!(Job, graph.job.id).status == :reconciliation_required
  end

  test "reconciliation list rejects a moving nonzero offset" do
    graph = create_job_graph()

    graph.job
    |> Job.changeset(%{status: :reconciliation_required})
    |> Repo.update!()

    error =
      assert_raise Mix.Error, fn ->
        ListReconciliations.run([
          "--limit",
          "10",
          "--offset",
          "0",
          "--offset",
          "1"
        ])
      end

    assert Exception.message(error) =~ "--offset must be 0"
    assert Exception.message(error) =~ "rerun the same offset-zero listing"
    assert Repo.get!(Job, graph.job.id).status == :reconciliation_required
  end

  test "offset-zero listing exposes the next row after a reviewed row is resolved" do
    graphs = [create_job_graph(), create_job_graph()]

    Enum.each(graphs, fn graph ->
      graph.job
      |> Job.changeset(%{status: :reconciliation_required})
      |> Repo.update!()
    end)

    assert :ok = ListReconciliations.run(["--limit", "1"])
    assert_receive {:mix_shell, :info, [first_output]}
    assert %{"jobs" => [%{"id" => first_id}], "total" => 2} = Jason.decode!(first_output)

    assert {:ok, _resolution} =
             JobReconciliation.resolve(
               first_id,
               :no_retry,
               "reviewed-no-retry-#{System.unique_integer([:positive])}",
               "owner@example.test"
             )

    assert :ok = ListReconciliations.run(["--limit", "1", "--offset", "0"])
    assert_receive {:mix_shell, :info, [second_output]}

    assert %{"jobs" => [%{"id" => second_id}], "total" => 1} =
             Jason.decode!(second_output)

    assert second_id != first_id
  end

  test "reconciliation resolution requires confirmation and never requeues the original" do
    graph = create_job_graph()

    graph.job
    |> Job.changeset(%{
      status: :reconciliation_required,
      last_error: "worker_credential_fenced_reconciliation_required"
    })
    |> Repo.update!()

    args = [
      "--job-id",
      graph.job.id,
      "--disposition",
      "no_retry",
      "--reference",
      "owner-reviewed-no-retry",
      "--actor",
      "owner@example.test"
    ]

    assert_raise Mix.Error, ~r/--confirm-reconciliation-disposition is required/, fn ->
      ResolveReconciliation.run(args)
    end

    assert :ok =
             ResolveReconciliation.run(args ++ ["--confirm-reconciliation-disposition"])

    assert_receive {:mix_shell, :info, [output]}
    decoded = Jason.decode!(output)
    assert decoded["jobId"] == graph.job.id
    assert decoded["status"] == "canceled"
    assert decoded["disposition"] == "no_retry"
    refute decoded["originalJobRequeued"]
    assert Repo.get!(Job, graph.job.id).status == :canceled
  end

  defp create_project do
    suffix = System.unique_integer([:positive])

    {:ok, project} =
      ControlPlane.create_project(%{
        name: "Operator project #{suffix}",
        slug: "operator-project-#{suffix}"
      })

    project
  end

  defp create_job_graph do
    project = create_project()
    suffix = System.unique_integer([:positive])

    {:ok, repository} =
      ControlPlane.create_repository(%{
        project_id: project.id,
        provider: :github,
        full_name: "owner/operator-repository-#{suffix}",
        github_repository_id: unique_repository_id(),
        clone_url: "https://github.com/owner/operator-repository-#{suffix}.git"
      })

    {:ok, work_item} =
      ControlPlane.create_work_item(%{
        project_id: project.id,
        tracker_kind: :linear,
        external_id: "operator-external-#{suffix}",
        identifier: "OP-#{suffix}",
        title: "Operator coordination test",
        state: "Todo"
      })

    {:ok, job} =
      ControlPlane.enqueue_job(%{
        work_item_id: work_item.id,
        repository_id: repository.id,
        kind: :agent
      })

    %{project: project, repository: repository, work_item: work_item, job: job}
  end

  defp repository_args(project_slug, full_name, repository_id) do
    [
      "--project-slug",
      project_slug,
      "--github-repository",
      full_name,
      "--github-repository-id",
      Integer.to_string(repository_id),
      "--actor",
      "owner@example.test"
    ]
  end

  defp project_args(name, slug, full_name, repository_id, actor \\ "owner@example.test") do
    [
      "--name",
      name,
      "--slug",
      slug,
      "--github-repository",
      full_name,
      "--github-repository-id",
      Integer.to_string(repository_id),
      "--linear-project",
      slug,
      "--actor",
      actor
    ]
  end

  defp repository_attrs(full_name, repository_id) do
    %{
      provider: :github,
      full_name: full_name,
      github_repository_id: repository_id,
      clone_url: "https://github.com/#{full_name}.git",
      default_branch: "main"
    }
  end

  defp dependency_args(job_id, depends_on_job_id, actor \\ "owner@example.test") do
    [
      "--job-id",
      job_id,
      "--depends-on-job-id",
      depends_on_job_id,
      "--actor",
      actor
    ]
  end

  defp unique_repository_id do
    System.unique_integer([:positive]) + 1_000_000_000
  end

  defp dependency_audit_count do
    Repo.aggregate(from(audit in AuditEvent, where: audit.action == "job.dependency_added"), :count)
  end
end
