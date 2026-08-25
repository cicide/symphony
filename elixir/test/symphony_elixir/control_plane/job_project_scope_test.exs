defmodule SymphonyElixir.ControlPlane.JobProjectScopeTest do
  use SymphonyElixir.DataCase, async: false

  import Ecto.Query

  alias Ecto.Adapters.SQL.Sandbox
  alias SymphonyElixir.ControlPlane
  alias SymphonyElixir.ControlPlane.Job
  alias SymphonyElixir.ControlPlane.Repository
  alias SymphonyElixir.ControlPlane.WorkItem

  test "database rejects a job whose work item and repository belong to different projects" do
    %{repository: repository, work_item: work_item} = cross_project_graph()

    assert {:error, :job_project_mismatch} =
             ControlPlane.enqueue_job(%{
               work_item_id: work_item.id,
               repository_id: repository.id,
               kind: :agent,
               payload: %{"prompt" => "must remain inside one project"},
               required_capabilities: []
             })

    assert Repo.aggregate(Job, :count) == 0

    direct_changeset =
      Job.changeset(%Job{}, %{
        project_id: work_item.project_id,
        work_item_id: work_item.id,
        repository_id: repository.id,
        kind: :agent,
        payload: %{"prompt" => "database-level project boundary"}
      })

    assert {:error, %Ecto.Changeset{} = changeset} = Repo.insert(direct_changeset)
    assert_constraint(changeset, :repository_id, "jobs_repository_project_fkey")
    assert Repo.aggregate(Job, :count) == 0
  end

  test "linked work items and repositories cannot be moved across project boundaries" do
    %{other_project: other_project, repository: repository, work_item: work_item} =
      same_project_graph()

    assert {:ok, _job} =
             ControlPlane.enqueue_job(%{
               work_item_id: work_item.id,
               repository_id: repository.id,
               kind: :agent,
               payload: %{"prompt" => "keep the project binding durable"},
               required_capabilities: []
             })

    assert {:error, repository_changeset} =
             repository
             |> Repository.changeset(%{project_id: other_project.id})
             |> Repo.update()

    assert_constraint(
      repository_changeset,
      :project_id,
      "jobs_repository_project_fkey"
    )

    assert {:error, work_item_changeset} =
             work_item
             |> WorkItem.changeset(%{project_id: other_project.id})
             |> Repo.update()

    assert_constraint(
      work_item_changeset,
      :project_id,
      "jobs_work_item_project_fkey"
    )
  end

  test "a concurrent parent move cannot race a job insert across projects" do
    graph = Sandbox.unboxed_run(Repo, &same_project_graph/0)

    on_exit(fn ->
      Sandbox.unboxed_run(Repo, fn ->
        Repo.delete_all(from(project in SymphonyElixir.ControlPlane.Project, where: project.id == ^graph.project.id))
        Repo.delete_all(from(project in SymphonyElixir.ControlPlane.Project, where: project.id == ^graph.other_project.id))
      end)
    end)

    parent = self()

    inserter =
      Task.async(fn ->
        :ok = Sandbox.checkout(Repo, sandbox: false)

        try do
          Repo.transaction(fn ->
            job =
              %Job{}
              |> Job.changeset(%{
                project_id: graph.project.id,
                work_item_id: graph.work_item.id,
                repository_id: graph.repository.id,
                kind: :agent,
                payload: %{"prompt" => "serialize the project boundary"}
              })
              |> Repo.insert!()

            send(parent, {:job_inserted, self()})

            receive do
              :commit_job -> job
            after
              5_000 -> Repo.rollback(:barrier_timeout)
            end
          end)
        after
          Sandbox.checkin(Repo)
        end
      end)

    assert_receive {:job_inserted, inserter_pid}, 5_000

    mover =
      Task.async(fn ->
        :ok = Sandbox.checkout(Repo, sandbox: false)

        try do
          graph.repository
          |> Repository.changeset(%{project_id: graph.other_project.id})
          |> Repo.update()
        after
          Sandbox.checkin(Repo)
        end
      end)

    assert Task.yield(mover, 100) == nil
    send(inserter_pid, :commit_job)

    assert {:ok, %Job{} = inserted_job} = Task.await(inserter, 5_000)
    assert {:error, %Ecto.Changeset{} = changeset} = Task.await(mover, 5_000)
    assert_constraint(changeset, :project_id, "jobs_repository_project_fkey")

    persisted_job = Sandbox.unboxed_run(Repo, fn -> Repo.get!(Job, inserted_job.id) end)
    assert persisted_job.project_id == graph.project.id
  end

  defp cross_project_graph do
    suffix = System.unique_integer([:positive])
    {:ok, work_item_project} = project("work-item", suffix)
    {:ok, repository_project} = project("repository", suffix)
    {:ok, work_item} = work_item(work_item_project.id, suffix)
    {:ok, repository} = repository(repository_project.id, suffix)

    %{repository: repository, work_item: work_item}
  end

  defp same_project_graph do
    suffix = System.unique_integer([:positive])
    {:ok, project} = project("bound", suffix)
    {:ok, other_project} = project("other", suffix)
    {:ok, work_item} = work_item(project.id, suffix)
    {:ok, repository} = repository(project.id, suffix)

    %{
      other_project: other_project,
      project: project,
      repository: repository,
      work_item: work_item
    }
  end

  defp project(kind, suffix) do
    ControlPlane.create_project(%{
      name: "Project Scope #{kind} #{suffix}",
      slug: "project-scope-#{kind}-#{suffix}"
    })
  end

  defp work_item(project_id, suffix) do
    ControlPlane.create_work_item(%{
      project_id: project_id,
      tracker_kind: :linear,
      external_id: "scope-external-#{suffix}",
      identifier: "SCOPE-#{suffix}",
      title: "Project scope invariant",
      state: "Todo"
    })
  end

  defp repository(project_id, suffix) do
    ControlPlane.create_repository(%{
      project_id: project_id,
      provider: :github,
      full_name: "owner/project-scope-#{suffix}",
      github_repository_id: suffix,
      clone_url: "https://github.com/owner/project-scope-#{suffix}.git"
    })
  end

  defp assert_constraint(changeset, field, expected_name) do
    assert {_message, options} = Keyword.fetch!(changeset.errors, field)
    assert options[:constraint] == :foreign
    assert options[:constraint_name] == expected_name
  end
end
