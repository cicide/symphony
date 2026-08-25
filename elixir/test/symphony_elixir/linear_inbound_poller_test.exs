defmodule SymphonyElixir.LinearInboundPollerTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias SymphonyElixir.ControlPlane.Project
  alias SymphonyElixir.ControlPlane.Repository
  alias SymphonyElixir.Linear.ControlPlaneClient
  alias SymphonyElixir.Linear.InboundPoller

  test "polls only enabled projects, resolves the current default ref, and passes the trusted SHA to sync" do
    parent = self()
    project_id = Ecto.UUID.generate()
    repository_id = Ecto.UUID.generate()

    project = project_fixture(project_id)

    repository = %Repository{
      id: repository_id,
      project_id: project_id,
      provider: :github,
      full_name: "owner/route-planner",
      github_repository_id: 123_456_789,
      clone_url: "https://github.com/owner/route-planner.git",
      default_branch: "main"
    }

    disabled_project = %Project{id: Ecto.UUID.generate(), settings: %{}}
    sha = String.duplicate("c", 40)

    assert {:ok, summary} =
             InboundPoller.run_once(
               provider_gate_fun: fn -> :ok end,
               projects_fun: fn -> [project, disabled_project] end,
               linear_client_fun: fn -> {:ok, :linear_client} end,
               github_client_fun: fn -> {:ok, :github_client} end,
               fetch_fun: fn client, slug, opts ->
                 send(parent, {:fetch, client, slug, opts})
                 {:ok, [issue_fixture()]}
               end,
               repositories_fun: fn ^project_id -> [repository] end,
               head_fun: fn client, full_name, github_repository_id, branch ->
                 send(parent, {:head, client, full_name, github_repository_id, branch})
                 {:ok, sha}
               end,
               sync_fun: fn synced_project_id, issues, opts ->
                 send(parent, {:sync, synced_project_id, issues, opts})

                 {:ok, %{work_items: 1, jobs_created: 1, jobs_updated: 0, jobs_canceled: 0, jobs_deferred: 0}}
               end,
               page_size: 25,
               max_pages: 3
             )

    assert summary == %{
             configured_projects: 1,
             synced_projects: 1,
             failed_projects: 0,
             work_items: 1,
             jobs_created: 1,
             jobs_deferred: 0
           }

    assert_receive {:fetch, :linear_client, "route-planner", [page_size: 25, max_pages: 3]}
    assert_receive {:head, :github_client, "owner/route-planner", 123_456_789, "main"}

    assert_receive {:sync, ^project_id, [_issue], sync_opts}
    assert sync_opts[:base_shas] == %{"owner/route-planner" => sha}
  end

  test "still syncs planning state without executable base SHAs when GitHub is unavailable" do
    project_id = Ecto.UUID.generate()
    repository = repository_fixture(project_id)
    parent = self()

    log =
      capture_log(fn ->
        assert {:ok, %{synced_projects: 1, jobs_deferred: 1}} =
                 InboundPoller.run_once(
                   provider_gate_fun: fn -> :ok end,
                   projects_fun: fn -> [project_fixture(project_id)] end,
                   linear_client_fun: fn -> {:ok, :linear_client} end,
                   github_client_fun: fn -> {:error, :missing_github_app_private_key} end,
                   fetch_fun: fn _client, _slug, _opts -> {:ok, [issue_fixture()]} end,
                   repositories_fun: fn ^project_id -> [repository] end,
                   sync_fun: fn ^project_id, [_issue], opts ->
                     send(parent, {:base_shas, opts[:base_shas]})

                     {:ok,
                      %{
                        work_items: 1,
                        jobs_created: 0,
                        jobs_updated: 0,
                        jobs_canceled: 0,
                        jobs_deferred: 1
                      }}
                   end
                 )
      end)

    assert_receive {:base_shas, %{}}
    assert log =~ "missing_github_app_private_key"
  end

  test "does not log provider error details" do
    project_id = Ecto.UUID.generate()
    secret_detail = "provider-secret-body"

    log =
      capture_log(fn ->
        assert {:ok, %{failed_projects: 1}} =
                 InboundPoller.run_once(
                   provider_gate_fun: fn -> :ok end,
                   projects_fun: fn -> [project_fixture(project_id)] end,
                   linear_client_fun: fn -> {:ok, :linear_client} end,
                   github_client_fun: fn -> {:error, :unconfigured} end,
                   fetch_fun: fn _client, _slug, _opts -> {:error, {:provider_error, secret_detail}} end,
                   repositories_fun: fn ^project_id -> [] end
                 )
      end)

    refute log =~ secret_detail
    assert log =~ "code=provider_failure"
  end

  test "a provider-rejected project does not prevent the next project from syncing" do
    rejected_project = project_fixture(Ecto.UUID.generate(), "rejected-project")
    accepted_project = project_fixture(Ecto.UUID.generate(), "accepted-project")
    parent = self()

    assert {:ok, client} =
             ControlPlaneClient.new(String.duplicate("a", 32),
               request_fun: fn opts ->
                 project_slug = get_in(opts, [:json, "variables", "projectSlug"])

                 issue =
                   if project_slug == "rejected-project" do
                     raw_issue_fixture("RP-REJECTED", String.duplicate("t", 1_001))
                   else
                     raw_issue_fixture("RP-ACCEPTED", "Accepted project")
                   end

                 {:ok,
                  %{
                    status: 200,
                    body: %{
                      "data" => %{
                        "issues" => %{
                          "nodes" => [issue],
                          "pageInfo" => %{"hasNextPage" => false, "endCursor" => nil}
                        }
                      }
                    }
                  }}
               end
             )

    assert {:ok, summary} =
             InboundPoller.run_once(
               provider_gate_fun: fn -> :ok end,
               projects_fun: fn -> [rejected_project, accepted_project] end,
               linear_client_fun: fn -> {:ok, client} end,
               github_client_fun: fn -> {:error, :unconfigured} end,
               repositories_fun: fn _project_id -> [] end,
               sync_fun: fn project_id, [issue], _opts ->
                 send(parent, {:synced_after_rejection, project_id, issue.identifier})

                 {:ok,
                  %{
                    work_items: 1,
                    jobs_created: 0,
                    jobs_updated: 0,
                    jobs_canceled: 0,
                    jobs_deferred: 1
                  }}
               end
             )

    assert summary == %{
             configured_projects: 2,
             synced_projects: 1,
             failed_projects: 1,
             work_items: 1,
             jobs_created: 0,
             jobs_deferred: 1
           }

    assert_receive {:synced_after_rejection, project_id, "RP-ACCEPTED"}
    assert project_id == accepted_project.id
    refute_received {:synced_after_rejection, _, "RP-REJECTED"}
  end

  defp project_fixture(project_id, project_slug \\ "route-planner") do
    %Project{
      id: project_id,
      settings: %{
        "linear_sync" => %{
          "enabled" => true,
          "project_slug" => project_slug,
          "allowed_states" => ["Todo"],
          "allowed_labels" => ["codex"],
          "default_repository" => "owner/route-planner"
        }
      }
    }
  end

  defp repository_fixture(project_id) do
    %Repository{
      id: Ecto.UUID.generate(),
      project_id: project_id,
      provider: :github,
      full_name: "owner/route-planner",
      github_repository_id: 987_654_321,
      clone_url: "https://github.com/owner/route-planner.git",
      default_branch: "main"
    }
  end

  defp issue_fixture do
    %{
      id: "linear-1",
      identifier: "RP-1",
      title: "Pilot",
      description: "Small task",
      priority: 2,
      state: %{"name" => "Todo", "type" => "unstarted"},
      labels: ["codex"],
      blockers: []
    }
  end

  defp raw_issue_fixture(identifier, title) do
    %{
      "id" => "linear-#{String.downcase(identifier)}",
      "identifier" => identifier,
      "title" => title,
      "description" => "Small task",
      "priority" => 2,
      "url" => "https://linear.app/example/issue/#{identifier}",
      "branchName" => "operator/#{String.downcase(identifier)}",
      "createdAt" => "2026-08-24T10:00:00.000Z",
      "updatedAt" => "2026-08-24T11:00:00.000Z",
      "project" => %{"id" => "project-route-planner", "name" => "RoutePlanner"},
      "state" => %{"id" => "state-todo", "name" => "Todo", "type" => "unstarted"},
      "assignee" => %{"id" => "user-1", "name" => "Operator"},
      "labels" => %{"nodes" => [%{"id" => "label-codex", "name" => "codex"}]},
      "inverseRelations" => %{
        "nodes" => [],
        "pageInfo" => %{"hasNextPage" => false}
      }
    }
  end
end
