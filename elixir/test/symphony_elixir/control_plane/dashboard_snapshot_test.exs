defmodule SymphonyElixir.ControlPlane.DashboardSnapshotTest do
  use SymphonyElixir.DataCase, async: false

  alias SymphonyElixir.ControlPlane
  alias SymphonyElixir.ControlPlane.Job
  alias SymphonyElixir.ControlPlane.Message
  alias SymphonyElixir.ControlPlane.Provision
  alias SymphonyElixir.ControlPlane.Snapshot

  test "operator inbox is bounded to operator recipients and unread count excludes worker handoffs" do
    suffix = System.unique_integer([:positive])

    {:ok, project} =
      ControlPlane.create_project(%{
        name: "Dashboard messages #{suffix}",
        slug: "dashboard-messages-#{suffix}"
      })

    {:ok, repository} =
      ControlPlane.create_repository(%{
        project_id: project.id,
        provider: :github,
        full_name: "owner/dashboard-messages-#{suffix}",
        github_repository_id: suffix,
        clone_url: "https://github.com/owner/dashboard-messages-#{suffix}.git"
      })

    {:ok, work_item} =
      ControlPlane.create_work_item(%{
        project_id: project.id,
        tracker_kind: :linear,
        external_id: "dashboard-messages-#{suffix}",
        identifier: "MSG-#{suffix}",
        title: "Display worker question",
        state: "Todo"
      })

    {:ok, job} =
      ControlPlane.enqueue_job(%{
        work_item_id: work_item.id,
        repository_id: repository.id,
        kind: :agent,
        payload: %{}
      })

    unread = insert_message!(job.id, "operator", "Question for owner", nil)
    read = insert_message!(job.id, "operator", "Already reviewed", DateTime.utc_now())
    _handoff = insert_message!(job.id, "next-agent", "Worker-visible handoff", nil)

    assert {:ok, snapshot} = Snapshot.load("owner@example.test")
    assert snapshot.counts.unread_messages == 1
    assert MapSet.new(Enum.map(snapshot.operator_messages, & &1.id)) == MapSet.new([unread.id, read.id])
    assert Enum.all?(snapshot.operator_messages, &(&1.recipient == "operator"))
    assert Enum.all?(snapshot.operator_messages, &Ecto.assoc_loaded?(&1.job.repository))
  end

  test "reconciliation jobs have a dedicated bounded projection" do
    suffix = System.unique_integer([:positive])

    {:ok, project} =
      ControlPlane.create_project(%{
        name: "Dashboard reconciliation #{suffix}",
        slug: "dashboard-reconciliation-#{suffix}"
      })

    {:ok, repository} =
      ControlPlane.create_repository(%{
        project_id: project.id,
        provider: :github,
        full_name: "owner/dashboard-reconciliation-#{suffix}",
        github_repository_id: suffix,
        clone_url: "https://github.com/owner/dashboard-reconciliation-#{suffix}.git"
      })

    {:ok, work_item} =
      ControlPlane.create_work_item(%{
        project_id: project.id,
        tracker_kind: :linear,
        external_id: "dashboard-reconciliation-#{suffix}",
        identifier: "RECON-#{suffix}",
        title: "Inspect ambiguous branch",
        state: "Todo"
      })

    {:ok, job} =
      ControlPlane.enqueue_job(%{
        work_item_id: work_item.id,
        repository_id: repository.id,
        kind: :agent,
        payload: %{"branch" => "codex/recon-#{suffix}"}
      })

    job
    |> Job.changeset(%{
      status: :reconciliation_required,
      last_error: "lease_expired_reconciliation_required"
    })
    |> Repo.update!()

    assert {:ok, snapshot} = Snapshot.load("owner@example.test")
    assert snapshot.counts.reconciliation_required == 1
    assert [%Job{id: job_id, status: :reconciliation_required}] = snapshot.reconciliation_jobs
    assert job_id == job.id
  end

  test "worker projection preloads assigned repository names" do
    suffix = System.unique_integer([:positive])

    {:ok, project} =
      ControlPlane.create_project(%{
        name: "Dashboard worker scopes #{suffix}",
        slug: "dashboard-worker-scopes-#{suffix}"
      })

    repositories =
      Enum.map(1..2, fn index ->
        repository_suffix = suffix * 10 + index

        {:ok, repository} =
          ControlPlane.create_repository(%{
            project_id: project.id,
            provider: :github,
            full_name: "owner/dashboard-worker-scope-#{repository_suffix}",
            github_repository_id: repository_suffix,
            clone_url: "https://github.com/owner/dashboard-worker-scope-#{repository_suffix}.git"
          })

        repository
      end)

    {:ok, %{worker: worker}} =
      Provision.create_worker(
        %{
          name: "dashboard-worker-#{suffix}",
          host: "dashboard-worker-#{suffix}.test",
          platform: "linux",
          capabilities: ["route-planner"],
          max_concurrency: 1,
          repository_ids: Enum.map(repositories, & &1.id),
          metadata: %{}
        },
        "owner@example.test"
      )

    assert {:ok, snapshot} = Snapshot.load("owner@example.test")
    projected_worker = Enum.find(snapshot.workers, &(&1.id == worker.id))

    assert Ecto.assoc_loaded?(projected_worker.repository_scopes)
    assert Enum.all?(projected_worker.repository_scopes, &Ecto.assoc_loaded?(&1.repository))

    assert MapSet.new(Enum.map(projected_worker.repository_scopes, & &1.repository.full_name)) ==
             MapSet.new(Enum.map(repositories, & &1.full_name))
  end

  defp insert_message!(job_id, recipient, body, read_at) do
    %Message{}
    |> Message.changeset(%{
      job_id: job_id,
      sender: "worker:test",
      recipient: recipient,
      kind: :status,
      body: body,
      payload: %{},
      read_at: read_at
    })
    |> Repo.insert!()
  end
end
