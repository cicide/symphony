defmodule SymphonyElixir.LinearControlPlaneClientTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.Linear.ControlPlaneClient

  test "creates only a bounded issue comment and redacts its credential" do
    parent = self()

    request_fun = fn opts ->
      send(parent, {:request, opts})

      {:ok,
       %{
         status: 200,
         body: %{
           "data" => %{
             "commentCreate" => %{"success" => true, "comment" => %{"id" => "comment-1"}}
           }
         }
       }}
    end

    api_key = "lin_api_" <> String.duplicate("s", 32)
    assert {:ok, client} = ControlPlaneClient.new(api_key, request_fun: request_fun)
    refute inspect(client) =~ api_key

    assert {:ok, "comment-1"} = ControlPlaneClient.create_comment(client, "issue-1", "Draft PR ready")
    assert_receive {:request, opts}
    assert opts[:url] == "https://api.linear.app/graphql"
    assert opts[:redirect] == false
    assert opts[:receive_timeout] == 30_000
    assert opts[:connect_options] == [timeout: 30_000]
    assert opts[:request_timeout] == 30_000
    assert opts[:compressed] == false
    assert opts[:decode_body] == false
    assert opts[:raw] == true
    assert opts[:retry] == false
    assert opts[:json]["operationName"] == "SymphonyCommentCreate"

    assert get_in(opts, [:json, "variables", "input"]) == %{
             "issueId" => "issue-1",
             "body" => "Draft PR ready"
           }

    assert {"authorization", ^api_key} = List.keyfind(opts[:headers], "authorization", 0)
  end

  test "returns bounded errors without response bodies" do
    assert {:ok, client} =
             ControlPlaneClient.new(String.duplicate("a", 32),
               request_fun: fn _opts -> {:ok, %{status: 429, body: "secret response"}} end
             )

    assert {:error, {:linear_status, 429}} =
             ControlPlaneClient.create_comment(client, "issue-1", "status")

    secret = "provider-secret-response"

    assert {:ok, failed_client} =
             ControlPlaneClient.new(String.duplicate("b", 32),
               request_fun: fn _opts -> {:error, {:transport_failure, secret}} end
             )

    result = ControlPlaneClient.create_comment(failed_client, "issue-1", "status")
    assert result == {:error, :linear_request_failed}
    refute inspect(result) =~ secret
  end

  test "polls a configured project with one fixed paginated query and preserves blocker routing metadata" do
    parent = self()
    api_key = "lin_api_" <> String.duplicate("p", 32)

    request_fun = fn opts ->
      send(parent, {:poll_request, opts})
      cursor = get_in(opts, [:json, "variables", "after"])

      nodes =
        case cursor do
          nil -> [raw_issue("issue-2", "RP-2", "Second")]
          "next-page" -> [raw_issue("issue-1", "RP-1", "First")]
        end

      {:ok,
       %{
         status: 200,
         body: %{
           "data" => %{
             "issues" => %{
               "nodes" => nodes,
               "pageInfo" => %{
                 "hasNextPage" => is_nil(cursor),
                 "endCursor" => if(is_nil(cursor), do: "next-page", else: nil)
               }
             }
           }
         }
       }}
    end

    assert {:ok, client} = ControlPlaneClient.new(api_key, request_fun: request_fun)
    refute inspect(client) =~ api_key

    assert {:ok, [first, second]} =
             ControlPlaneClient.fetch_project_issues(client, "route-planner", page_size: 1, max_pages: 2)

    assert first.identifier == "RP-1"
    assert second.identifier == "RP-2"
    assert first.labels == ["codex", "ios"]

    assert [%{"identifier" => "API-7", "project" => %{"id" => "project-api", "name" => "API"}}] =
             first.blockers

    assert_receive {:poll_request, first_request}
    assert first_request[:url] == "https://api.linear.app/graphql"
    assert first_request[:redirect] == false
    assert first_request[:json]["operationName"] == "SymphonyControlPlaneIssues"
    assert first_request[:json]["variables"]["projectSlug"] == "route-planner"
    assert first_request[:json]["variables"]["after"] == nil
    refute first_request[:json]["query"] =~ "route-planner"
    assert {"authorization", ^api_key} = List.keyfind(first_request[:headers], "authorization", 0)

    assert_receive {:poll_request, second_request}
    assert second_request[:json]["variables"]["after"] == "next-page"
  end

  test "fails closed on page bounds and redacts GraphQL error details" do
    secret_detail = "secret-provider-detail"

    assert {:ok, page_client} =
             ControlPlaneClient.new(String.duplicate("a", 32),
               request_fun: fn _opts ->
                 {:ok,
                  %{
                    status: 200,
                    body: %{
                      "data" => %{
                        "issues" => %{
                          "nodes" => [raw_issue("issue-1", "RP-1", "First")],
                          "pageInfo" => %{"hasNextPage" => true, "endCursor" => "more"}
                        }
                      }
                    }
                  }}
               end
             )

    assert {:error, :linear_page_limit_exceeded} =
             ControlPlaneClient.fetch_project_issues(page_client, "route-planner", max_pages: 1)

    assert {:ok, error_client} =
             ControlPlaneClient.new(String.duplicate("b", 32),
               request_fun: fn _opts ->
                 {:ok, %{status: 200, body: %{"errors" => [%{"message" => secret_detail}]}}}
               end
             )

    result = ControlPlaneClient.fetch_project_issues(error_client, "route-planner")
    assert result == {:error, :linear_graphql_error}
    refute inspect(result) =~ secret_detail
  end

  test "fails closed when blocker relations exceed the bounded relation page" do
    issue = put_in(raw_issue("issue-1", "RP-1", "First"), ["inverseRelations", "pageInfo", "hasNextPage"], true)

    assert {:ok, client} =
             ControlPlaneClient.new(String.duplicate("r", 32),
               request_fun: fn _opts ->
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

    assert {:error, :linear_relation_limit_exceeded} =
             ControlPlaneClient.fetch_project_issues(client, "route-planner")
  end

  test "accepts exact title and canonical URL byte limits and rejects one byte more" do
    exact_title = String.duplicate("t", 1_000)
    exact_url = canonical_url(2_048)

    assert {:ok, [%{title: ^exact_title, url: ^exact_url}]} =
             raw_issue("issue-exact", "RP-EXACT", exact_title)
             |> Map.put("url", exact_url)
             |> fetch_single_issue()

    assert {:error, :invalid_linear_issue} =
             raw_issue("issue-title-long", "RP-TITLE-LONG", exact_title <> "t")
             |> fetch_single_issue()

    assert {:error, :invalid_linear_issue} =
             raw_issue("issue-url-long", "RP-URL-LONG", "Bounded URL")
             |> Map.put("url", exact_url <> "u")
             |> fetch_single_issue()
  end

  defp fetch_single_issue(issue) do
    {:ok, client} =
      ControlPlaneClient.new(String.duplicate("a", 32),
        request_fun: fn _opts ->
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

    ControlPlaneClient.fetch_project_issues(client, "route-planner")
  end

  defp canonical_url(byte_length) do
    prefix = "https://linear.app/"
    prefix <> String.duplicate("u", byte_length - byte_size(prefix))
  end

  defp raw_issue(id, identifier, title) do
    %{
      "id" => id,
      "identifier" => identifier,
      "title" => title,
      "description" => "Implement a bounded pilot change.",
      "priority" => 2,
      "url" => "https://linear.app/example/issue/#{identifier}",
      "branchName" => "user-supplied/#{String.downcase(identifier)}",
      "createdAt" => "2026-08-24T10:00:00.000Z",
      "updatedAt" => "2026-08-24T11:00:00.000Z",
      "project" => %{"id" => "project-route-planner", "name" => "RoutePlanner"},
      "state" => %{"id" => "state-todo", "name" => "Todo", "type" => "unstarted"},
      "assignee" => %{"id" => "user-1", "name" => "Operator"},
      "labels" => %{"nodes" => [%{"id" => "label-1", "name" => "Codex"}, %{"id" => "label-2", "name" => "iOS"}]},
      "inverseRelations" => %{
        "nodes" => [
          %{
            "type" => "blocks",
            "issue" => %{
              "id" => "blocker-7",
              "identifier" => "API-7",
              "project" => %{"id" => "project-api", "name" => "API"},
              "state" => %{"id" => "state-done", "name" => "Done", "type" => "completed"}
            }
          }
        ],
        "pageInfo" => %{"hasNextPage" => false}
      }
    }
  end
end
