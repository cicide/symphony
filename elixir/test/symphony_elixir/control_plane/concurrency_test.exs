defmodule SymphonyElixir.ControlPlaneConcurrencyTest do
  use ExUnit.Case, async: false

  import Ecto.Query

  alias Ecto.Adapters.SQL.Sandbox
  alias SymphonyElixir.ControlPlane
  alias SymphonyElixir.ControlPlane.AuditEvent
  alias SymphonyElixir.ControlPlane.Job
  alias SymphonyElixir.ControlPlane.JobDependency
  alias SymphonyElixir.ControlPlane.OutboxEvent
  alias SymphonyElixir.ControlPlane.Project
  alias SymphonyElixir.ControlPlane.RepositoryCredentialRateLimit
  alias SymphonyElixir.ControlPlane.Run
  alias SymphonyElixir.ControlPlane.Worker
  alias SymphonyElixir.DataCase
  alias SymphonyElixir.Repo

  test "FOR UPDATE SKIP LOCKED permits exactly one claim across independent PostgreSQL connections" do
    graph = Sandbox.unboxed_run(Repo, &fixture_graph/0)

    on_exit(fn -> cleanup_graph(graph) end)

    now = DateTime.add(DateTime.utc_now(), 1, :second)
    parent = self()

    tasks =
      Enum.map(graph.workers, fn worker ->
        Task.async(fn ->
          :ok = Sandbox.checkout(Repo, sandbox: false)

          try do
            send(parent, {:ready, self()})

            receive do
              :claim ->
                ControlPlane.claim_next_job(
                  worker.id,
                  worker.credential_generation,
                  "#{worker.name}/session",
                  now: now
                )
            after
              5_000 -> {:error, :barrier_timeout}
            end
          after
            Sandbox.checkin(Repo)
          end
        end)
      end)

    task_pids = Enum.map(tasks, & &1.pid)
    Enum.each(task_pids, fn task_pid -> assert_receive {:ready, ^task_pid}, 5_000 end)
    Enum.each(task_pids, &send(&1, :claim))

    results = Enum.map(tasks, &Task.await(&1, 5_000))
    job_id = graph.job.id

    assert Enum.count(results, &match?({:ok, %{job: %Job{id: ^job_id}}}, &1)) == 1
    assert Enum.count(results, &match?({:error, :no_job_available}, &1)) == 1

    run_count =
      Sandbox.unboxed_run(Repo, fn ->
        Repo.aggregate(from(run in Run, where: run.job_id == ^job_id), :count)
      end)

    assert run_count == 1
  end

  test "repository credential limits are atomic and independent per purpose" do
    graph =
      Sandbox.unboxed_run(Repo, fn ->
        graph = fixture_graph()
        worker = hd(graph.workers)

        {:ok, claim} =
          ControlPlane.claim_next_job(
            worker.id,
            worker.credential_generation,
            "#{worker.name}/session"
          )

        Map.merge(graph, %{claim: claim, worker: worker})
      end)

    on_exit(fn -> cleanup_graph(graph) end)

    now = DateTime.add(DateTime.utc_now(), 1, :second)
    parent = self()

    tasks =
      Enum.map(1..6, fn _attempt ->
        Task.async(fn ->
          :ok = Sandbox.checkout(Repo, sandbox: false)

          try do
            send(parent, {:ready, self()})

            receive do
              :authorize ->
                ControlPlane.authorize_repository_credentials(
                  graph.claim.run.id,
                  graph.worker.id,
                  graph.worker.credential_generation,
                  graph.claim.lease_token,
                  graph.claim.fencing_token,
                  :fetch,
                  now: now,
                  max_issuances_per_purpose: 2,
                  window_seconds: 60
                )
            after
              5_000 -> {:error, :barrier_timeout}
            end
          after
            Sandbox.checkin(Repo)
          end
        end)
      end)

    task_pids = Enum.map(tasks, & &1.pid)
    Enum.each(task_pids, fn task_pid -> assert_receive {:ready, ^task_pid}, 5_000 end)
    Enum.each(task_pids, &send(&1, :authorize))

    results = Enum.map(tasks, &Task.await(&1, 5_000))

    assert Enum.count(results, &match?({:ok, _authorization}, &1)) == 2

    assert Enum.count(
             results,
             &match?({:error, {:repository_credential_rate_limited, 60}}, &1)
           ) == 4

    buckets =
      Sandbox.unboxed_run(Repo, fn ->
        assert {:ok, _authorization} =
                 ControlPlane.authorize_repository_credentials(
                   graph.claim.run.id,
                   graph.worker.id,
                   graph.worker.credential_generation,
                   graph.claim.lease_token,
                   graph.claim.fencing_token,
                   :push,
                   now: now,
                   max_issuances_per_purpose: 2,
                   window_seconds: 60
                 )

        Repo.all(
          from(rate_limit in RepositoryCredentialRateLimit,
            where: rate_limit.run_id == ^graph.claim.run.id
          )
        )
      end)

    assert Map.new(buckets, &{&1.purpose, &1.request_count}) == %{fetch: 2, push: 1}
  end

  test "dependency graph mutations serialize cycle checks across disjoint endpoint rows" do
    graph = Sandbox.unboxed_run(Repo, &dependency_fixture_graph/0)

    on_exit(fn -> cleanup_dependency_graph(graph) end)

    [job_a, job_b, job_c, job_d] = graph.jobs
    parent = self()

    candidates = [
      %{job_id: job_a.id, depends_on_job_id: job_b.id},
      %{job_id: job_c.id, depends_on_job_id: job_d.id}
    ]

    tasks =
      Enum.map(candidates, fn attrs ->
        Task.async(fn ->
          :ok = Sandbox.checkout(Repo, sandbox: false)

          try do
            send(parent, {:dependency_ready, self()})

            receive do
              :add_dependency -> ControlPlane.add_dependency(attrs, "owner:concurrency-test")
            after
              5_000 -> {:error, :barrier_timeout}
            end
          after
            Sandbox.checkin(Repo)
          end
        end)
      end)

    task_pids = Enum.map(tasks, & &1.pid)

    Enum.each(task_pids, fn task_pid ->
      assert_receive {:dependency_ready, ^task_pid}, 5_000
    end)

    Enum.each(task_pids, &send(&1, :add_dependency))
    results = Enum.map(tasks, &Task.await(&1, 10_000))

    assert Enum.count(results, &match?({:ok, %JobDependency{}}, &1)) == 1
    assert Enum.count(results, &match?({:error, :job_dependency_cycle}, &1)) == 1

    Sandbox.unboxed_run(Repo, fn ->
      job_ids = Enum.map(graph.jobs, & &1.id)

      dependency_ids =
        Repo.all(
          from(dependency in JobDependency,
            where: dependency.job_id in ^job_ids,
            select: dependency.id
          )
        )

      assert length(dependency_ids) == 3

      assert Repo.aggregate(
               from(event in AuditEvent,
                 where:
                   event.action == "job.dependency_added" and
                     event.target_id in ^dependency_ids
               ),
               :count
             ) == 3
    end)
  end

  defp fixture_graph do
    suffix = System.unique_integer([:positive])

    {:ok, project} =
      ControlPlane.create_project(%{name: "Race #{suffix}", slug: "race-#{suffix}"})

    {:ok, repository} =
      ControlPlane.create_repository(%{
        project_id: project.id,
        provider: :github,
        full_name: "owner/race-#{suffix}",
        github_repository_id: suffix,
        clone_url: "https://github.com/owner/race-#{suffix}.git"
      })

    {:ok, work_item} =
      ControlPlane.create_work_item(%{
        project_id: project.id,
        tracker_kind: :linear,
        external_id: "race-external-#{suffix}",
        identifier: "RACE-#{suffix}",
        title: "Concurrent claim",
        state: "Todo"
      })

    workers =
      Enum.map(["macos", "windows"], fn platform ->
        {:ok, worker} =
          ControlPlane.register_worker(%{
            name: "race-#{platform}-#{suffix}",
            host: "race-#{platform}-host-#{suffix}",
            platform: platform,
            status: :online,
            draining: false,
            registered_credential_generation: 1,
            capabilities: [],
            repository_ids: [repository.id],
            credential: "#{String.duplicate(platform, 16)}-#{suffix}"
          })

        worker
      end)

    {:ok, job} =
      ControlPlane.enqueue_job(%{
        work_item_id: work_item.id,
        repository_id: repository.id,
        kind: :agent
      })

    %{project: project, workers: workers, job: job}
  end

  defp dependency_fixture_graph do
    graph = fixture_graph()
    first_job = graph.job

    additional_jobs =
      Enum.map(1..3, fn _index ->
        {:ok, job} =
          ControlPlane.enqueue_job(%{
            work_item_id: first_job.work_item_id,
            repository_id: first_job.repository_id,
            kind: :agent
          })

        job
      end)

    [job_a, job_b, job_c, job_d] = [first_job | additional_jobs]

    {:ok, _dependency} =
      ControlPlane.add_dependency(%{job_id: job_b.id, depends_on_job_id: job_c.id})

    {:ok, _dependency} =
      ControlPlane.add_dependency(%{job_id: job_d.id, depends_on_job_id: job_a.id})

    Map.put(graph, :jobs, [job_a, job_b, job_c, job_d])
  end

  defp cleanup_graph(graph) do
    Sandbox.unboxed_run(Repo, fn ->
      run_ids =
        Repo.all(from(run in Run, where: run.job_id == ^graph.job.id, select: run.id))

      Repo.delete_all(from(event in OutboxEvent, where: event.aggregate_id == ^graph.job.id))

      DataCase.delete_audit_events!(from(event in AuditEvent, where: event.target_id in ^[graph.job.id | run_ids]))

      Repo.delete_all(from(job in Job, where: job.id == ^graph.job.id))
      Repo.delete!(Repo.get!(Project, graph.project.id))

      Repo.delete_all(from(worker in Worker, where: worker.id in ^Enum.map(graph.workers, & &1.id)))
    end)
  end

  defp cleanup_dependency_graph(graph) do
    Sandbox.unboxed_run(Repo, fn ->
      job_ids = Enum.map(graph.jobs, & &1.id)

      dependency_ids =
        Repo.all(
          from(dependency in JobDependency,
            where: dependency.job_id in ^job_ids or dependency.depends_on_job_id in ^job_ids,
            select: dependency.id
          )
        )

      Repo.delete_all(from(event in OutboxEvent, where: event.aggregate_id in ^job_ids))

      DataCase.delete_audit_events!(
        from(event in AuditEvent,
          where: event.target_id in ^(job_ids ++ dependency_ids)
        )
      )

      Repo.delete_all(from(job in Job, where: job.id in ^job_ids))
      Repo.delete!(Repo.get!(Project, graph.project.id))
      Repo.delete_all(from(worker in Worker, where: worker.id in ^Enum.map(graph.workers, & &1.id)))
    end)
  end
end
