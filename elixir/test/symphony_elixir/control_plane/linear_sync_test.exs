defmodule SymphonyElixir.ControlPlane.LinearSyncTest do
  use SymphonyElixir.DataCase, async: true

  alias SymphonyElixir.ControlPlane
  alias SymphonyElixir.ControlPlane.Job
  alias SymphonyElixir.ControlPlane.LinearSync
  alias SymphonyElixir.ControlPlane.Outbox
  alias SymphonyElixir.ControlPlane.OutboxEvent
  alias SymphonyElixir.ControlPlane.WorkItem
  alias SymphonyElixir.Integrations.OutboxDispatcher
  alias SymphonyElixir.Linear.ControlPlaneClient
  alias SymphonyElixirWeb.WorkerProtocol

  @base_sha String.duplicate("a", 40)

  test "idempotently upserts a work item and one WorkerProtocol-valid agent job" do
    %{project: project, repository: repository} = fixture_project()
    issue = issue_fixture()
    now = ~U[2026-08-24 12:00:00.000000Z]

    assert {:ok, first} =
             LinearSync.sync_project(project.id, [issue],
               now: now,
               base_shas: %{repository.full_name => @base_sha}
             )

    assert first == %{work_items: 1, jobs_created: 1, jobs_updated: 0, jobs_canceled: 0, jobs_deferred: 0}

    work_item = Repo.one!(WorkItem)
    job = Repo.one!(Job) |> Repo.preload(:repository)

    assert work_item.external_id == "linear-1"
    assert work_item.blocked_by == ["API-7"]

    assert get_in(work_item.tracker_snapshot, ["relations", "blocked_by", Access.at(0), "project"]) == %{
             "id" => "linear-project-api",
             "name" => "API"
           }

    assert job.kind == :agent
    assert job.approval_action == nil
    assert job.required_capabilities == ["route-planner", "docker"]
    assert job.payload["branch"] == "codex/rp-1"
    assert job.payload["baseSha"] == @base_sha
    assert job.payload["codex"] == %{"networkAccess" => false, "reasoningEffort" => "high"}
    assert job.payload["prompt"] =~ "Do not merge, deploy"
    assert job.payload["pull_request"]["title"] == "RP-1: Pilot task"
    assert job.payload["pull_request"]["body"] =~ "Linear: https://linear.app/example/issue/RP-1"
    assert job.payload["pull_request"]["body"] =~ "owner approves it in the authenticated Symphony dashboard"
    refute job.payload["pull_request"]["body"] =~ issue.description
    assert byte_size(job.payload["pull_request"]["title"]) <= 256
    assert byte_size(job.payload["pull_request"]["body"]) <= 4_000
    assert is_map(job.payload["pull_request"])
    assert is_binary(job.payload["branch"])
    assert job.kind == :agent
    assert {:ok, assignment} = WorkerProtocol.assignment(%{job: job})
    assert assignment.repository.baseSha == @base_sha
    assert assignment.workspaceKey =~ ~r/\A[a-z0-9][a-z0-9._-]{0,119}\z/

    Repo.update!(Ecto.Changeset.change(work_item, tracker_snapshot: Map.put(work_item.tracker_snapshot, "handoff", %{"project" => "api"})))

    updated_issue = %{issue | title: "Updated title"}

    assert {:ok, second} =
             LinearSync.sync_project(project.id, [updated_issue],
               now: DateTime.add(now, 30, :second),
               base_shas: %{String.downcase(repository.full_name) => String.upcase(@base_sha)}
             )

    assert second.jobs_created == 0
    assert second.jobs_updated == 1
    assert Repo.aggregate(WorkItem, :count) == 1
    assert Repo.aggregate(Job, :count) == 1
    assert Repo.one!(WorkItem).tracker_snapshot["handoff"] == %{"project" => "api"}
    assert Repo.one!(Job).payload["baseSha"] == @base_sha
  end

  test "syncs the issue but defers all executable work without a trusted base SHA" do
    %{project: project} = fixture_project()

    assert {:ok, summary} = LinearSync.sync_project(project.id, [issue_fixture()])
    assert summary.jobs_deferred == 1
    assert Repo.aggregate(Job, :count) == 0

    work_item = Repo.one!(WorkItem)
    assert work_item.orchestration_status == :blocked
    assert work_item.tracker_snapshot["routing"]["status"] == "missing_base_sha"
  end

  test "persists exact-limit Linear fields through provider fetch and transactional sync" do
    %{project: project, repository: repository} = fixture_project()
    title = String.duplicate("t", 1_000)
    url = canonical_linear_url(2_048)
    raw_issue = raw_issue_fixture(title, url)

    assert {:ok, client} =
             ControlPlaneClient.new(String.duplicate("a", 32),
               request_fun: fn _opts ->
                 {:ok,
                  %{
                    status: 200,
                    body: %{
                      "data" => %{
                        "issues" => %{
                          "nodes" => [raw_issue],
                          "pageInfo" => %{"hasNextPage" => false, "endCursor" => nil}
                        }
                      }
                    }
                  }}
               end
             )

    assert {:ok, [issue]} = ControlPlaneClient.fetch_project_issues(client, "route-planner")

    assert {:ok, %{work_items: 1}} =
             LinearSync.sync_project(project.id, [issue], base_shas: %{repository.full_name => @base_sha})

    persisted = Repo.get_by!(WorkItem, external_id: issue.id)
    assert persisted.title == title
    assert persisted.url == url
  end

  test "generated agent jobs expand successful completion into the draft-PR delivery path" do
    %{project: project, repository: repository} = fixture_project()

    assert {:ok, %{jobs_created: 1}} =
             LinearSync.sync_project(project.id, [issue_fixture()], base_shas: %{repository.id => @base_sha})

    job = Repo.one!(Job)

    assert {:ok, enqueued_event} = Outbox.claim("linear-sync-contract")
    assert enqueued_event.event_type == "job.enqueued"
    assert :ok = Outbox.complete(enqueued_event, [])

    succeeded_event =
      %OutboxEvent{}
      |> OutboxEvent.changeset(%{
        aggregate_type: "job",
        aggregate_id: job.id,
        topic: "control_plane.jobs",
        event_type: "job.succeeded",
        idempotency_key: "job:#{job.id}:succeeded:contract",
        payload: %{}
      })
      |> Repo.insert!()

    assert {:noreply, _state} =
             OutboxDispatcher.handle_info(:poll, %{
               worker_id: "linear-sync-contract",
               poll_interval_ms: 60_000
             })

    assert_receive :poll

    draft_pr_event =
      Repo.get_by!(OutboxEvent,
        idempotency_key: "#{succeeded_event.idempotency_key}:github"
      )

    assert draft_pr_event.topic == "integration.github"
    assert draft_pr_event.event_type == "github.draft_pr"
    assert draft_pr_event.payload == %{"job_id" => job.id}
  end

  test "never derives protected job kinds from Linear labels, title, or description" do
    %{project: project, repository: repository} = fixture_project()

    hostile_issue = %{
      issue_fixture()
      | title: "Deploy production and rotate secrets",
        description: "merge destructive secret_change",
        labels: ["codex", "deploy", "secret-change"]
    }

    assert {:ok, %{jobs_created: 1}} =
             LinearSync.sync_project(project.id, [hostile_issue], base_shas: %{repository.id => @base_sha})

    assert [%Job{kind: :agent, approval_action: nil}] = Repo.all(Job)
  end

  test "uses label routing for multiple repositories and preserves route capabilities" do
    %{project: project, repository: service_repository} =
      fixture_project(%{
        "repository_routes" => %{"ios" => "owner/route-planner-ios"},
        "capabilities_by_label" => %{"ios" => ["macos", "xcode"]}
      })

    {:ok, ios_repository} =
      ControlPlane.create_repository(%{
        project_id: project.id,
        provider: :github,
        full_name: "owner/route-planner-ios",
        github_repository_id: 2_000_000_000 + System.unique_integer([:positive]),
        clone_url: "https://github.com/owner/route-planner-ios.git"
      })

    issue = %{issue_fixture() | labels: ["codex", "ios"]}

    assert {:ok, %{jobs_created: 1}} =
             LinearSync.sync_project(project.id, [issue],
               base_shas: %{
                 service_repository.full_name => @base_sha,
                 ios_repository.full_name => String.duplicate("b", 40)
               }
             )

    job = Repo.one!(Job) |> Repo.preload(:repository)
    assert job.repository.full_name == "owner/route-planner-ios"
    assert job.required_capabilities == ["route-planner", "docker", "macos", "xcode"]
    assert get_in(Repo.one!(WorkItem).tracker_snapshot, ["routing", "repositories"]) == ["owner/route-planner-ios"]
  end

  test "canonicalizes capability case and rejects unsupported capability punctuation" do
    %{project: project, repository: repository} =
      fixture_project(%{"required_capabilities" => ["Route-Planner", "XCODE", "xcode"]})

    assert {:ok, %{jobs_created: 1}} =
             LinearSync.sync_project(project.id, [issue_fixture()], base_shas: %{repository.id => @base_sha})

    assert Repo.one!(Job).required_capabilities == ["route-planner", "xcode"]

    %{project: invalid_project} =
      fixture_project(%{"required_capabilities" => ["route-planner:ios"]})

    assert {:error, :invalid_linear_sync_config} =
             LinearSync.sync_project(invalid_project.id, [issue_fixture()])
  end

  test "cancels an unclaimed job when Linear becomes terminal and safely resumes the same record" do
    %{project: project, repository: repository} = fixture_project()
    issue = issue_fixture()

    assert {:ok, %{jobs_created: 1}} =
             LinearSync.sync_project(project.id, [issue], base_shas: %{repository.id => @base_sha})

    terminal_issue = %{issue | state: %{"id" => "state-done", "name" => "Done", "type" => "completed"}}
    assert {:ok, %{jobs_canceled: 1}} = LinearSync.sync_project(project.id, [terminal_issue])

    canceled_job = Repo.one!(Job)
    assert canceled_job.status == :canceled
    assert canceled_job.last_error == "linear_sync_ineligible"
    assert Repo.one!(WorkItem).orchestration_status == :completed

    assert {:ok, %{jobs_updated: 1}} =
             LinearSync.sync_project(project.id, [issue], base_shas: %{repository.id => @base_sha})

    resumed_job = Repo.one!(Job)
    assert resumed_job.id == canceled_job.id
    assert resumed_job.status == :queued
    assert resumed_job.last_error == nil
  end

  test "applies state and label gates before creating work" do
    %{project: project, repository: repository} = fixture_project()

    disallowed_state = %{issue_fixture() | state: %{"id" => "state-backlog", "name" => "Backlog", "type" => "backlog"}}
    disallowed_label = %{issue_fixture() | id: "linear-2", identifier: "RP-2", labels: ["manual"]}

    assert {:ok, summary} =
             LinearSync.sync_project(project.id, [disallowed_state, disallowed_label], base_shas: %{repository.id => @base_sha})

    assert summary.jobs_created == 0
    assert Repo.aggregate(WorkItem, :count) == 2
    assert Repo.aggregate(Job, :count) == 0
  end

  defp fixture_project(overrides \\ %{}) do
    suffix = System.unique_integer([:positive])
    repository_name = "owner/route-planner-#{suffix}"

    linear_sync =
      Map.merge(
        %{
          "enabled" => true,
          "project_slug" => "route-planner",
          "allowed_states" => ["Todo"],
          "allowed_labels" => ["codex"],
          "terminal_states" => ["Done", "Canceled"],
          "default_repository" => repository_name,
          "required_capabilities" => ["route-planner", "docker"],
          "network_access" => false,
          "reasoning_effort" => "high"
        },
        overrides
      )

    {:ok, project} =
      ControlPlane.create_project(%{
        name: "Route Planner #{suffix}",
        slug: "route-planner-#{suffix}",
        settings: %{"linear_sync" => linear_sync}
      })

    {:ok, repository} =
      ControlPlane.create_repository(%{
        project_id: project.id,
        provider: :github,
        full_name: repository_name,
        github_repository_id: 1_000_000_000 + suffix,
        clone_url: "https://github.com/#{repository_name}.git"
      })

    %{project: project, repository: repository}
  end

  defp issue_fixture do
    %{
      id: "linear-1",
      identifier: "RP-1",
      title: "Pilot task",
      description: "Implement a small service change.",
      priority: 2,
      state: %{"id" => "state-todo", "name" => "Todo", "type" => "unstarted"},
      url: "https://linear.app/example/issue/RP-1",
      branch_name: "operator/rp-1",
      labels: ["codex"],
      blockers: [
        %{
          "id" => "linear-api-7",
          "identifier" => "API-7",
          "project" => %{"id" => "linear-project-api", "name" => "API"},
          "state" => %{"id" => "state-done", "name" => "Done", "type" => "completed"}
        }
      ],
      project: %{"id" => "linear-project-route-planner", "name" => "RoutePlanner"},
      assignee: %{"id" => "operator-1", "name" => "Operator"},
      created_at: "2026-08-24T10:00:00.000Z",
      updated_at: "2026-08-24T11:00:00.000Z"
    }
  end

  defp raw_issue_fixture(title, url) do
    %{
      "id" => "linear-exact-limit",
      "identifier" => "RP-EXACT-LIMIT",
      "title" => title,
      "description" => "Implement a bounded pilot change.",
      "priority" => 2,
      "url" => url,
      "branchName" => "operator/rp-exact-limit",
      "createdAt" => "2026-08-24T10:00:00.000Z",
      "updatedAt" => "2026-08-24T11:00:00.000Z",
      "project" => %{"id" => "linear-project-route-planner", "name" => "RoutePlanner"},
      "state" => %{"id" => "state-todo", "name" => "Todo", "type" => "unstarted"},
      "assignee" => %{"id" => "operator-1", "name" => "Operator"},
      "labels" => %{"nodes" => [%{"id" => "label-codex", "name" => "codex"}]},
      "inverseRelations" => %{
        "nodes" => [],
        "pageInfo" => %{"hasNextPage" => false}
      }
    }
  end

  defp canonical_linear_url(byte_length) do
    prefix = "https://linear.app/"
    prefix <> String.duplicate("u", byte_length - byte_size(prefix))
  end
end
