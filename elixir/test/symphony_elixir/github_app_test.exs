defmodule SymphonyElixir.GitHubAppTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.GitHubApp.Client
  alias SymphonyElixir.GitHubApp.JWT

  @head_sha String.duplicate("a", 40)
  @base_sha String.duplicate("b", 40)

  setup_all do
    private_key = :public_key.generate_key({:rsa, 2048, 65_537})
    pem_entry = :public_key.pem_entry_encode(:RSAPrivateKey, private_key)
    %{private_key_pem: [pem_entry] |> :public_key.pem_encode() |> IO.iodata_to_binary()}
  end

  test "generates a short-lived RS256 app JWT with clock-skew allowance", %{private_key_pem: pem} do
    now = ~U[2026-08-24 12:00:00Z]
    assert {:ok, token} = JWT.generate("Iv1.client-id", pem, now)
    [header, claims, signature] = String.split(token, ".")

    assert Jason.decode!(Base.url_decode64!(header, padding: false)) == %{
             "alg" => "RS256",
             "typ" => "JWT"
           }

    assert Jason.decode!(Base.url_decode64!(claims, padding: false)) == %{
             "iss" => "Iv1.client-id",
             "iat" => DateTime.to_unix(now) - 60,
             "exp" => DateTime.to_unix(now) + 540
           }

    assert byte_size(Base.url_decode64!(signature, padding: false)) > 0
  end

  test "requests a repository-scoped installation token", %{private_key_pem: pem} do
    parent = self()

    request_fun = fn opts ->
      send(parent, {:github_request, opts})

      {:ok,
       %{
         status: 201,
         body:
           installation_token_body(
             "installation-secret-value",
             %{"contents" => "write", "pull_requests" => "write"}
           )
       }}
    end

    assert {:ok, client} =
             Client.new(
               app_id: "Iv1.client-id",
               installation_id: 123,
               private_key_pem: pem,
               request_fun: request_fun
             )

    assert {:ok, token = %{token: "installation-secret-value"}} =
             Client.installation_token(client, "example/route-planner", 1_296_269)

    refute inspect(token) =~ "installation-secret-value"
    refute inspect(client) =~ pem
    refute inspect(client) =~ "request_fun"
    assert_receive {:github_request, opts}
    assert opts[:url] == "https://api.github.com/app/installations/123/access_tokens"
    assert opts[:receive_timeout] == 30_000
    assert opts[:connect_options] == [timeout: 30_000]
    assert opts[:request_timeout] == 30_000
    assert opts[:compressed] == false
    assert opts[:decode_body] == false
    assert opts[:raw] == true
    assert opts[:retry] == false
    assert opts[:json]["repository_ids"] == [1_296_269]

    assert opts[:json]["permissions"] == %{
             "contents" => "write",
             "pull_requests" => "write"
           }

    authorization = opts[:headers] |> Map.new() |> Map.fetch!("authorization")
    assert String.starts_with?(authorization, "Bearer ")
    refute authorization =~ "installation-secret-value"
  end

  test "worker repository tokens receive only the requested contents permission", %{
    private_key_pem: pem
  } do
    parent = self()

    request_fun = fn opts ->
      send(parent, {:github_request, opts})

      {:ok,
       %{
         status: 201,
         body: installation_token_body("worker-secret-value-12345", opts[:json]["permissions"])
       }}
    end

    assert {:ok, client} = client(pem, request_fun)

    for {access, permission} <- [read: "read", write: "write"] do
      assert {:ok, %{token: "worker-secret-value-12345"}} =
               Client.repository_token(client, "example/route-planner", 1_296_269, access)

      assert_receive {:github_request, opts}

      assert opts[:json] == %{
               "repository_ids" => [1_296_269],
               "permissions" => %{"contents" => permission}
             }
    end
  end

  test "rejects installation tokens whose returned repository or permissions exceed the request",
       %{
         private_key_pem: pem
       } do
    expected_permissions = %{"contents" => "read"}
    valid = installation_token_body("scoped-token-value-12345", expected_permissions)

    cases = [
      {put_in(valid, ["repositories", Access.at(0), "id"], 999), :github_repository_scope_mismatch},
      {put_in(valid, ["repositories", Access.at(0), "full_name"], "other/route-planner"), :github_repository_scope_mismatch},
      {put_in(valid, ["permissions", "administration"], "write"), :github_permission_scope_mismatch},
      {Map.put(
         valid,
         "repositories",
         valid["repositories"] ++ [%{"id" => 2, "full_name" => "example/other"}]
       ), :invalid_github_installation_token_response}
    ]

    for {body, expected_error} <- cases do
      request_fun = fn _opts -> {:ok, %{status: 201, body: body}} end
      assert {:ok, client} = client(pem, request_fun)

      assert {:error, ^expected_error} =
               Client.repository_token(client, "example/route-planner", 1_296_269, :read)
    end
  end

  test "resolves a default branch head with a repository-scoped read token", %{
    private_key_pem: pem
  } do
    parent = self()

    {:ok, responses} =
      Agent.start_link(fn ->
        [
          %{
            status: 201,
            body: installation_token_body("read-token-value-12345", %{"contents" => "read"})
          },
          %{
            status: 200,
            body: %{
              "ref" => "refs/heads/main",
              "object" => %{"sha" => String.upcase(String.duplicate("a", 40))}
            }
          }
        ]
      end)

    request_fun = fn opts ->
      send(parent, {:github_request, opts})
      response = Agent.get_and_update(responses, fn [next | rest] -> {next, rest} end)
      {:ok, response}
    end

    assert {:ok, client} = client(pem, request_fun)

    expected_sha = String.duplicate("a", 40)

    assert {:ok, ^expected_sha} =
             Client.default_branch_head(client, "example/route-planner", 1_296_269, "main")

    assert_receive {:github_request, token_request}
    assert token_request[:json]["permissions"] == %{"contents" => "read"}
    assert_receive {:github_request, ref_request}
    assert String.ends_with?(ref_request[:url], "/repos/example/route-planner/git/ref/heads/main")
  end

  test "creates only codex feature branches", %{private_key_pem: pem} do
    {:ok, calls} = Agent.start_link(fn -> [] end)

    request_fun = fn opts ->
      Agent.update(calls, &[opts | &1])

      cond do
        String.ends_with?(opts[:url], "/access_tokens") ->
          {:ok, %{status: 201, body: installation_token_body("operation-token-value-12345")}}

        opts[:method] == :get and String.ends_with?(opts[:url], "/git/ref/heads/main") ->
          {:ok, %{status: 200, body: %{"object" => %{"sha" => "abc123"}}}}

        opts[:method] == :post and String.ends_with?(opts[:url], "/git/refs") ->
          {:ok, %{status: 201, body: %{"ref" => "refs/heads/codex/route-1"}}}
      end
    end

    assert {:ok, client} = client(pem, request_fun)

    assert {:ok, %{"ref" => "refs/heads/codex/route-1"}} =
             Client.create_feature_branch(
               client,
               "example/route-planner",
               1_296_269,
               "codex/route-1",
               "main"
             )

    assert {:error, :invalid_feature_branch} =
             Client.create_feature_branch(
               client,
               "example/route-planner",
               1_296_269,
               "main",
               "main"
             )

    calls = Agent.get(calls, &Enum.reverse/1)
    assert length(calls) == 3
    assert List.last(calls)[:json] == %{"ref" => "refs/heads/codex/route-1", "sha" => "abc123"}
  end

  test "reconciles 409 and 422 branch creates after the owned branch advances", %{
    private_key_pem: pem
  } do
    for status <- [409, 422] do
      existing_branch = %{
        "ref" => "refs/heads/codex/route-#{status}",
        "object" => %{"sha" => "advanced-after-create"}
      }

      {:ok, responses} =
        Agent.start_link(fn ->
          [
            %{status: 201, body: installation_token_body("operation-token-value-12345")},
            %{status: 200, body: %{"object" => %{"sha" => "base-sha"}}},
            %{status: status, body: %{"message" => "Reference already exists"}},
            %{status: 200, body: existing_branch}
          ]
        end)

      request_fun = queued_request_fun(responses, self())
      assert {:ok, client} = client(pem, request_fun)
      branch = "codex/route-#{status}"

      assert {:ok, ^existing_branch} =
               Client.create_feature_branch(
                 client,
                 "example/route-planner",
                 1_296_269,
                 branch,
                 "main"
               )

      assert_receive {:github_request, token_request}
      assert String.ends_with?(token_request[:url], "/access_tokens")

      assert_receive {:github_request, base_request}
      assert base_request[:method] == :get
      assert String.ends_with?(base_request[:url], "/git/ref/heads/main")

      assert_receive {:github_request, create_request}
      assert create_request[:method] == :post
      assert String.ends_with?(create_request[:url], "/git/refs")

      assert_receive {:github_request, reconcile_request}
      assert reconcile_request[:method] == :get
      assert String.ends_with?(reconcile_request[:url], "/git/ref/heads/codex%2Froute-#{status}")
      assert Agent.get(responses, & &1) == []
    end
  end

  test "creates a draft pull request and refuses to modify a ready pull request", %{
    private_key_pem: pem
  } do
    {:ok, responses} =
      Agent.start_link(fn ->
        [
          %{status: 201, body: installation_token_body("operation-token-value-12345")},
          %{status: 200, body: []},
          %{status: 200, body: branch_ref_body("codex/route-7", @head_sha)},
          %{status: 201, body: %{"number" => 7, "draft" => true}}
        ]
      end)

    request_fun = queued_request_fun(responses)
    assert {:ok, client} = client(pem, request_fun)

    attrs = %{
      head: "codex/route-7",
      base: "main",
      title: "Route planner change",
      body: "Draft body"
    }

    assert {:ok, %{"number" => 7, "draft" => true}} =
             Client.create_or_update_draft_pull_request(
               client,
               "example/route-planner",
               1_296_269,
               attrs,
               @head_sha
             )

    {:ok, ready_responses} =
      Agent.start_link(fn ->
        [
          %{status: 201, body: installation_token_body("operation-token-value-12345")},
          %{status: 200, body: [%{"number" => 7, "draft" => false}]}
        ]
      end)

    assert {:ok, ready_client} = client(pem, queued_request_fun(ready_responses))

    assert {:error, :pull_request_is_not_draft} =
             Client.create_or_update_draft_pull_request(
               ready_client,
               "example/route-planner",
               1_296_269,
               attrs,
               @head_sha
             )
  end

  test "reconciles an ambiguous draft create by head and updates only the draft", %{
    private_key_pem: pem
  } do
    parent = self()

    {:ok, responses} =
      Agent.start_link(fn ->
        [
          %{status: 201, body: installation_token_body("operation-token-value-12345")},
          %{status: 200, body: []},
          %{status: 200, body: branch_ref_body("codex/route-7", @head_sha)},
          %{status: 422, body: %{"message" => "A pull request already exists"}},
          %{status: 200, body: [%{"number" => 7, "draft" => true}]},
          %{status: 200, body: draft_pull_request_body()},
          %{status: 200, body: branch_ref_body("codex/route-7", @head_sha)},
          %{status: 200, body: %{"number" => 7, "draft" => true, "base" => %{"ref" => "main"}}}
        ]
      end)

    assert {:ok, client} = client(pem, queued_request_fun(responses, parent))

    attrs = %{
      head: "codex/route-7",
      base: "main",
      title: "Route planner change",
      body: "Draft body"
    }

    assert {:ok, %{"number" => 7, "draft" => true}} =
             Client.create_or_update_draft_pull_request(
               client,
               "example/route-planner",
               1_296_269,
               attrs,
               @head_sha
             )

    calls = receive_requests(8)

    list_calls =
      Enum.filter(calls, &(&1[:method] == :get and String.ends_with?(&1[:url], "/pulls")))

    assert length(list_calls) == 2

    assert Enum.any?(calls, fn opts ->
             opts[:method] == :get and String.ends_with?(opts[:url], "/pulls/7")
           end)

    ref_calls =
      Enum.filter(calls, fn opts ->
        opts[:method] == :get and String.ends_with?(opts[:url], "/git/ref/heads/codex%2Froute-7")
      end)

    assert length(ref_calls) == 2

    assert Enum.all?(list_calls, fn opts ->
             opts[:params] == %{state: "open", head: "example:codex/route-7", per_page: 10}
           end)

    create_request =
      Enum.find(calls, &(&1[:method] == :post and String.ends_with?(&1[:url], "/pulls")))

    assert create_request[:json] == %{
             "head" => "codex/route-7",
             "base" => "main",
             "title" => "Route planner change",
             "body" => "Draft body",
             "draft" => true
           }

    update_request = Enum.find(calls, &(&1[:method] == :patch))
    assert String.ends_with?(update_request[:url], "/pulls/7")

    assert update_request[:json] == %{
             "base" => "main",
             "title" => "Route planner change",
             "body" => "Draft body"
           }

    assert Agent.get(responses, & &1) == []
  end

  test "does not update a ready pull request found after an ambiguous create", %{
    private_key_pem: pem
  } do
    {:ok, responses} =
      Agent.start_link(fn ->
        [
          %{status: 201, body: installation_token_body("operation-token-value-12345")},
          %{status: 200, body: []},
          %{status: 200, body: branch_ref_body("codex/route-7", @head_sha)},
          %{status: 422, body: %{"message" => "A pull request already exists"}},
          %{status: 200, body: [%{"number" => 7, "draft" => false}]}
        ]
      end)

    assert {:ok, client} = client(pem, queued_request_fun(responses, self()))

    attrs = %{
      head: "codex/route-7",
      base: "main",
      title: "Route planner change",
      body: "Draft body"
    }

    assert {:error, :pull_request_is_not_draft} =
             Client.create_or_update_draft_pull_request(
               client,
               "example/route-planner",
               1_296_269,
               attrs,
               @head_sha
             )

    calls = receive_requests(5)
    refute Enum.any?(calls, &(&1[:method] == :patch))
    assert Agent.get(responses, & &1) == []
  end

  test "does not create a pull request when the remote branch SHA does not match", %{
    private_key_pem: pem
  } do
    {:ok, responses} =
      Agent.start_link(fn ->
        [
          %{status: 201, body: installation_token_body("operation-token-value-12345")},
          %{status: 200, body: []},
          %{
            status: 200,
            body: branch_ref_body("codex/route-7", String.duplicate("c", 40))
          }
        ]
      end)

    assert {:ok, client} = client(pem, queued_request_fun(responses, self()))

    assert {:error, :github_branch_head_mismatch} =
             Client.create_or_update_draft_pull_request(
               client,
               "example/route-planner",
               1_296_269,
               draft_attrs(),
               @head_sha
             )

    calls = receive_requests(3)
    refute Enum.any?(calls, &pull_request_mutation?/1)
    assert Agent.get(responses, & &1) == []
  end

  test "does not update a listed draft until its full identity and SHA are verified", %{
    private_key_pem: pem
  } do
    wrong_head =
      put_in(draft_pull_request_body(), ["head", "sha"], String.duplicate("c", 40))

    {:ok, responses} =
      Agent.start_link(fn ->
        [
          %{status: 201, body: installation_token_body("operation-token-value-12345")},
          %{status: 200, body: [%{"number" => 7, "draft" => true}]},
          %{status: 200, body: wrong_head}
        ]
      end)

    assert {:ok, client} = client(pem, queued_request_fun(responses, self()))

    assert {:error, :github_pull_request_identity_mismatch} =
             Client.create_or_update_draft_pull_request(
               client,
               "example/route-planner",
               1_296_269,
               draft_attrs(),
               @head_sha
             )

    calls = receive_requests(3)
    refute Enum.any?(calls, &pull_request_mutation?/1)
    assert Agent.get(responses, & &1) == []
  end

  test "pins requests to the canonical GitHub API origin", %{private_key_pem: pem} do
    assert {:ok, pinned_client} =
             Client.new(
               app_id: "app",
               installation_id: 1,
               private_key_pem: pem,
               api_url: "https://api.github.com/"
             )

    assert pinned_client.api_url == "https://api.github.com"

    for api_url <- [
          "http://api.github.com",
          "https://github.example",
          "https://api.github.com.evil.example",
          "https://attacker@api.github.com",
          "https://api.github.com/v3",
          "https://api.github.com:444"
        ] do
      assert {:error, :invalid_github_api_url} =
               Client.new(
                 app_id: "app",
                 installation_id: 1,
                 private_key_pem: pem,
                 api_url: api_url
               )
    end
  end

  test "rejects missing credentials" do
    assert {:error, :missing_github_app_private_key} =
             Client.new(app_id: "app", installation_id: 1, private_key_pem: "")
  end

  test "returns only fixed transport and status errors", %{private_key_pem: pem} do
    secret = "https://user:provider-secret@example.test/error"

    assert {:ok, status_client} =
             client(pem, fn _opts ->
               {:ok,
                %{
                  status: 403,
                  body: %{"message" => secret, "documentation_url" => secret}
                }}
             end)

    status_result =
      Client.installation_token(status_client, "example/route-planner", 1_296_269)

    assert status_result == {:error, {:github_status, 403, %{}}}
    refute inspect(status_result) =~ "provider-secret"

    assert {:ok, failed_client} =
             client(pem, fn _opts -> {:error, {:transport_failure, secret}} end)

    transport_result =
      Client.installation_token(failed_client, "example/route-planner", 1_296_269)

    assert transport_result == {:error, :github_request_failed}
    refute inspect(transport_result) =~ "provider-secret"
  end

  defp client(pem, request_fun) do
    Client.new(
      app_id: "Iv1.client-id",
      installation_id: 123,
      private_key_pem: pem,
      request_fun: request_fun
    )
  end

  defp installation_token_body(
         token,
         permissions \\ %{"contents" => "write", "pull_requests" => "write"},
         full_name \\ "example/route-planner"
       ) do
    %{
      "token" => token,
      "expires_at" => "2026-08-24T13:00:00Z",
      "permissions" => permissions,
      "repository_selection" => "selected",
      "repositories" => [%{"id" => 1_296_269, "full_name" => full_name}]
    }
  end

  defp branch_ref_body(branch, sha) do
    %{"ref" => "refs/heads/#{branch}", "object" => %{"sha" => sha}}
  end

  defp draft_attrs do
    %{
      head: "codex/route-7",
      base: "main",
      title: "Route planner change",
      body: "Draft body"
    }
  end

  defp draft_pull_request_body do
    %{
      "number" => 7,
      "html_url" => "https://github.com/example/route-planner/pull/7",
      "draft" => true,
      "merged" => false,
      "state" => "open",
      "head" => %{
        "ref" => "codex/route-7",
        "sha" => @head_sha,
        "repo" => %{"id" => 1_296_269, "full_name" => "example/route-planner"}
      },
      "base" => %{
        "ref" => "main",
        "sha" => @base_sha,
        "repo" => %{"id" => 1_296_269, "full_name" => "example/route-planner"}
      },
      "requested_reviewers" => [],
      "requested_teams" => []
    }
  end

  defp pull_request_mutation?(opts) do
    opts[:method] == :patch or
      (opts[:method] == :post and String.ends_with?(opts[:url], "/pulls"))
  end

  defp queued_request_fun(responses, recipient \\ nil) do
    fn opts ->
      if recipient, do: send(recipient, {:github_request, opts})

      Agent.get_and_update(responses, fn
        [response | rest] -> {{:ok, response}, rest}
        [] -> {{:error, :unexpected_request}, []}
      end)
    end
  end

  defp receive_requests(count) do
    Enum.map(1..count, fn _index ->
      assert_receive {:github_request, opts}
      opts
    end)
  end
end
