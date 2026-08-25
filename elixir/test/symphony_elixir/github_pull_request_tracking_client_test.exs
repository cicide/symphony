defmodule SymphonyElixir.GitHubPullRequestTrackingClientTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.GitHubApp.Client
  alias SymphonyElixir.GitHubApp.Client.InstallationToken

  @repository_id 1_296_269
  @repository "example/route-planner"
  @head_sha String.duplicate("a", 40)
  @base_sha String.duplicate("b", 40)

  setup_all do
    private_key = :public_key.generate_key({:rsa, 2048, 65_537})
    pem_entry = :public_key.pem_entry_encode(:RSAPrivateKey, private_key)
    %{private_key_pem: [pem_entry] |> :public_key.pem_encode() |> IO.iodata_to_binary()}
  end

  test "reads only the fixed PR, checks, status, and review endpoints with read scopes", %{
    private_key_pem: pem
  } do
    parent = self()

    responses = [
      %{status: 201, body: tracking_token_body()},
      %{status: 200, body: pull_request_body()},
      %{
        status: 200,
        body: %{
          "total_count" => 2,
          "check_runs" => [
            %{"head_sha" => @head_sha, "status" => "completed", "conclusion" => "success"},
            %{"head_sha" => @head_sha, "status" => "completed", "conclusion" => "neutral"}
          ]
        }
      },
      %{
        status: 200,
        body: %{
          "sha" => @head_sha,
          "state" => "success",
          "total_count" => 1,
          "statuses" => [%{"sha" => @head_sha, "state" => "success"}],
          "repository" => repository_identity()
        }
      },
      %{
        status: 200,
        body: [
          %{"id" => 41, "state" => "APPROVED", "user" => %{"id" => 7}}
        ]
      }
    ]

    {:ok, queue} = Agent.start_link(fn -> responses end)

    request_fun = fn opts ->
      send(parent, {:request, opts})
      Agent.get_and_update(queue, fn [next | rest] -> {{:ok, next}, rest} end)
    end

    assert {:ok, client} = client(pem, request_fun)

    assert {:ok, snapshot} =
             Client.pull_request_status(
               client,
               @repository,
               @repository_id,
               7,
               "codex/rp-7",
               "main"
             )

    assert snapshot.number == 7
    assert snapshot.url == "https://github.com/example/route-planner/pull/7"
    assert snapshot.head_sha == @head_sha
    assert snapshot.check_state == :success
    assert snapshot.review_state == :approved
    assert snapshot.check_run_count == 2
    assert snapshot.status_context_count == 1
    assert snapshot.review_count == 1

    calls = receive_requests(5)
    token_call = hd(calls)

    assert token_call[:json] == %{
             "repository_ids" => [@repository_id],
             "permissions" => %{
               "checks" => "read",
               "pull_requests" => "read",
               "statuses" => "read"
             }
           }

    read_calls = tl(calls)
    assert Enum.all?(read_calls, &(&1[:method] == :get))

    assert Enum.map(read_calls, &URI.parse(&1[:url]).path) == [
             "/repos/example/route-planner/pulls/7",
             "/repos/example/route-planner/commits/#{@head_sha}/check-runs",
             "/repos/example/route-planner/commits/#{@head_sha}/status",
             "/repos/example/route-planner/pulls/7/reviews"
           ]

    refute Enum.any?(calls, &(&1[:method] in [:patch, :put, :delete]))
  end

  test "normalizes failure precedence and pending review requests", %{private_key_pem: pem} do
    responses = [
      %{status: 201, body: tracking_token_body()},
      %{
        status: 200,
        body:
          pull_request_body(%{
            "requested_reviewers" => [%{"id" => 99}],
            "requested_teams" => []
          })
      },
      %{
        status: 200,
        body: %{
          "total_count" => 1,
          "check_runs" => [
            %{"head_sha" => @head_sha, "status" => "completed", "conclusion" => "failure"}
          ]
        }
      },
      %{
        status: 200,
        body: %{
          "sha" => @head_sha,
          "state" => "pending",
          "total_count" => 1,
          "statuses" => [%{"sha" => @head_sha, "state" => "pending"}],
          "repository" => repository_identity()
        }
      },
      %{status: 200, body: []}
    ]

    {:ok, queue} = Agent.start_link(fn -> responses end)
    assert {:ok, client} = client(pem, queued_request_fun(queue))

    assert {:ok, snapshot} =
             Client.pull_request_status(
               client,
               @repository,
               @repository_id,
               7,
               "codex/rp-7",
               "main"
             )

    assert snapshot.check_state == :failure
    assert snapshot.review_state == :pending
  end

  test "rejects created PR responses that change URL, repository, branch, or head SHA" do
    valid = pull_request_body()

    assert {:ok, snapshot} =
             Client.created_pull_request_snapshot(
               valid,
               @repository,
               @repository_id,
               "codex/rp-7",
               "main",
               @head_sha
             )

    assert snapshot.draft
    assert snapshot.state == :open

    invalid_responses = [
      Map.put(valid, "html_url", "https://github.com/example/other/pull/7"),
      put_in(valid, ["head", "repo", "id"], 999),
      put_in(valid, ["head", "ref"], "codex/other"),
      put_in(valid, ["head", "sha"], String.duplicate("c", 40)),
      Map.put(valid, "draft", false)
    ]

    for response <- invalid_responses do
      assert {:error, _reason} =
               Client.created_pull_request_snapshot(
                 response,
                 @repository,
                 @repository_id,
                 "codex/rp-7",
                 "main",
                 @head_sha
               )
    end
  end

  test "fails closed before check calls when the PR repository identity is wrong", %{
    private_key_pem: pem
  } do
    parent = self()

    responses = [
      %{status: 201, body: tracking_token_body()},
      %{status: 200, body: put_in(pull_request_body(), ["base", "repo", "id"], 999)}
    ]

    {:ok, queue} = Agent.start_link(fn -> responses end)

    request_fun = fn opts ->
      send(parent, {:request, opts})
      Agent.get_and_update(queue, fn [next | rest] -> {{:ok, next}, rest} end)
    end

    assert {:ok, client} = client(pem, request_fun)

    assert {:error, :github_repository_scope_mismatch} =
             Client.pull_request_status(
               client,
               @repository,
               @repository_id,
               7,
               "codex/rp-7",
               "main"
             )

    assert length(receive_requests(2)) == 2
    refute_receive {:request, _opts}
  end

  test "refuses expired or differently scoped reusable tracking tokens", %{
    private_key_pem: pem
  } do
    request_fun = fn _opts -> flunk("an invalid reusable token must fail before HTTP") end
    assert {:ok, client} = client(pem, request_fun)

    valid = %InstallationToken{
      token: "tracking-secret-value-12345",
      expires_at: "2099-08-24T13:00:00Z",
      repository_id: @repository_id,
      repository_full_name: @repository,
      permissions: %{
        "checks" => "read",
        "pull_requests" => "read",
        "statuses" => "read"
      }
    }

    invalid_tokens = [
      %{valid | expires_at: "2020-01-01T00:00:00Z"},
      %{valid | repository_id: 999},
      %{valid | permissions: Map.put(valid.permissions, "contents", "read")}
    ]

    for token <- invalid_tokens do
      assert {:error, :invalid_github_tracking_token} =
               Client.pull_request_status_with_token(
                 client,
                 token,
                 @repository,
                 @repository_id,
                 7,
                 "codex/rp-7",
                 "main"
               )
    end
  end

  defp client(pem, request_fun) do
    Client.new(
      app_id: "Iv1.client-id",
      installation_id: 123,
      private_key_pem: pem,
      request_fun: request_fun
    )
  end

  defp queued_request_fun(queue) do
    fn _opts ->
      Agent.get_and_update(queue, fn [next | rest] -> {{:ok, next}, rest} end)
    end
  end

  defp tracking_token_body do
    %{
      "token" => "tracking-secret-value-12345",
      "expires_at" => "2099-08-24T13:00:00Z",
      "permissions" => %{
        "checks" => "read",
        "pull_requests" => "read",
        "statuses" => "read"
      },
      "repository_selection" => "selected",
      "repositories" => [repository_identity()]
    }
  end

  defp pull_request_body(overrides \\ %{}) do
    Map.merge(
      %{
        "number" => 7,
        "html_url" => "https://github.com/example/route-planner/pull/7",
        "draft" => true,
        "merged" => false,
        "state" => "open",
        "head" => %{
          "ref" => "codex/rp-7",
          "sha" => @head_sha,
          "repo" => repository_identity()
        },
        "base" => %{
          "ref" => "main",
          "sha" => @base_sha,
          "repo" => repository_identity()
        },
        "requested_reviewers" => [],
        "requested_teams" => []
      },
      overrides
    )
  end

  defp repository_identity, do: %{"id" => @repository_id, "full_name" => @repository}

  defp receive_requests(count) do
    Enum.map(1..count, fn _index ->
      assert_receive {:request, opts}
      opts
    end)
  end
end
