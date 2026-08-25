defmodule SymphonyElixir.GitHubCredentialBrokerTest do
  use SymphonyElixir.DataCase, async: false

  import Ecto.Query

  alias SymphonyElixir.ControlPlane
  alias SymphonyElixir.ControlPlane.AuditEvent
  alias SymphonyElixir.GitHubApp.Client
  alias SymphonyElixir.GitHubApp.CredentialBroker

  test "issues redacted read and write credentials only for the current agent lease" do
    graph = claimed_graph(:agent)
    now = ~U[2026-08-24 12:00:00Z]
    parent = self()

    request_fun = fn opts ->
      send(parent, {:github_request, opts})

      {:ok,
       %{
         status: 201,
         body: %{
           "token" => "github-worker-token-#{String.duplicate("x", 32)}",
           "expires_at" => "2026-08-24T13:00:00Z",
           "permissions" => opts[:json]["permissions"],
           "repository_selection" => "selected",
           "repositories" => [
             %{
               "id" => graph.github_repository_id,
               "full_name" => "owner/#{graph.repository_name}"
             }
           ]
         }
       }}
    end

    assert {:ok, client} = github_client(request_fun)

    for {purpose, permission} <- [fetch: "read", push: "write"] do
      assert {:ok, credential} =
               CredentialBroker.issue(
                 graph.claim.run.id,
                 graph.worker.id,
                 graph.worker.credential_generation,
                 graph.claim.lease_token,
                 graph.claim.fencing_token,
                 purpose,
                 github_client: client,
                 now: now
               )

      assert credential.username == "x-access-token"
      assert credential.password =~ "github-worker-token-"
      assert credential.expires_at == "2026-08-24T13:00:00Z"
      refute inspect(credential) =~ credential.password

      assert_receive {:github_request, opts}

      assert opts[:json] == %{
               "repository_ids" => [graph.github_repository_id],
               "permissions" => %{"contents" => permission}
             }
    end

    actions =
      Repo.all(
        from(event in AuditEvent,
          where: event.target_id == ^graph.claim.run.id,
          select: event.action
        )
      )

    assert "repository_credential.fetch.authorized" in actions
    assert "repository_credential.push.authorized" in actions
  end

  test "rotation during GitHub token issuance prevents the stale request from receiving the token" do
    graph = claimed_graph(:agent)
    parent = self()
    provider_token = "github-worker-token-#{String.duplicate("z", 32)}"

    request_fun = fn opts ->
      send(parent, {:github_token_request_paused, self()})

      receive do
        :continue_github_token_request ->
          {:ok,
           %{
             status: 201,
             body: %{
               "token" => provider_token,
               "expires_at" => DateTime.utc_now() |> DateTime.add(3_600, :second) |> DateTime.to_iso8601(),
               "permissions" => opts[:json]["permissions"],
               "repository_selection" => "selected",
               "repositories" => [
                 %{
                   "id" => graph.github_repository_id,
                   "full_name" => "owner/#{graph.repository_name}"
                 }
               ]
             }
           }}
      after
        5_000 ->
          flunk("timed out waiting to resume the GitHub token request")
      end
    end

    assert {:ok, client} = github_client(request_fun)

    task =
      Task.async(fn ->
        CredentialBroker.issue(
          graph.claim.run.id,
          graph.worker.id,
          graph.worker.credential_generation,
          graph.claim.lease_token,
          graph.claim.fencing_token,
          :fetch,
          github_client: client
        )
      end)

    assert_receive {:github_token_request_paused, request_pid}, 5_000

    assert {:ok, %{worker: rotated, credential: replacement}} =
             ControlPlane.rotate_worker_credential(graph.worker.id, "owner@example.test")

    send(request_pid, :continue_github_token_request)

    assert {:error, :worker_credential_stale} = result = Task.await(task, 5_000)
    refute inspect(result) =~ provider_token
    refute inspect(result) =~ replacement
    assert rotated.credential_generation > graph.worker.credential_generation

    persisted_wire =
      [
        Repo.reload!(graph.claim.job),
        Repo.reload!(graph.claim.run),
        Repo.all(from(event in AuditEvent, where: event.target_id == ^graph.claim.run.id))
      ]
      |> inspect()

    refute persisted_wire =~ provider_token
    refute persisted_wire =~ replacement
  end

  test "rejects stale fences and protected approval actions before calling GitHub" do
    parent = self()

    request_fun = fn _opts ->
      send(parent, :github_called)
      flunk("GitHub must not be called for a rejected authorization")
    end

    assert {:ok, client} = github_client(request_fun)
    agent = claimed_graph(:agent)

    assert {:error, :lease_lost} =
             CredentialBroker.issue(
               agent.claim.run.id,
               agent.worker.id,
               agent.worker.credential_generation,
               agent.claim.lease_token,
               agent.claim.fencing_token + 1,
               :fetch,
               github_client: client
             )

    agent_with_protected_action = claimed_graph(:agent)

    agent_with_protected_action.claim.job
    |> Ecto.Changeset.change(approval_action: :merge)
    |> Repo.update!()

    assert {:error, :repository_credentials_not_allowed} =
             CredentialBroker.issue(
               agent_with_protected_action.claim.run.id,
               agent_with_protected_action.worker.id,
               agent_with_protected_action.worker.credential_generation,
               agent_with_protected_action.claim.lease_token,
               agent_with_protected_action.claim.fencing_token,
               :push,
               github_client: client
             )

    refute_received :github_called
  end

  test "persists a bounded operator-visible error for invalid GitHub App scope" do
    graph = claimed_graph(:agent)
    now = ~U[2026-08-24 12:00:00Z]

    request_fun = fn opts ->
      {:ok,
       %{
         status: 201,
         body: %{
           "token" => "github-worker-token-#{String.duplicate("x", 32)}",
           "expires_at" => "2026-08-24T13:00:00Z",
           "permissions" => Map.put(opts[:json]["permissions"], "actions", "read"),
           "repository_selection" => "selected",
           "repositories" => [
             %{
               "id" => graph.github_repository_id,
               "full_name" => "owner/#{graph.repository_name}"
             }
           ]
         }
       }}
    end

    assert {:ok, client} = github_client(request_fun)

    assert {:error, {:repository_credential_configuration_error, :github_permission_scope_mismatch}} =
             CredentialBroker.issue(
               graph.claim.run.id,
               graph.worker.id,
               graph.worker.credential_generation,
               graph.claim.lease_token,
               graph.claim.fencing_token,
               :fetch,
               github_client: client,
               now: now
             )

    assert Repo.reload!(graph.claim.job).last_error ==
             "repository_credential_configuration_error:github_permission_scope_mismatch"

    assert %AuditEvent{metadata: metadata} =
             Repo.get_by!(AuditEvent,
               target_id: graph.claim.run.id,
               action: "repository_credential.configuration_error"
             )

    assert metadata["code"] == "github_permission_scope_mismatch"
  end

  defp claimed_graph(kind) do
    suffix = System.unique_integer([:positive])
    repository_name = "credential-broker-#{suffix}"

    {:ok, project} =
      ControlPlane.create_project(%{
        name: "Credential Broker #{suffix}",
        slug: "credential-broker-#{suffix}"
      })

    {:ok, repository} =
      ControlPlane.create_repository(%{
        project_id: project.id,
        provider: :github,
        full_name: "owner/#{repository_name}",
        github_repository_id: suffix,
        clone_url: "https://github.com/owner/#{repository_name}.git"
      })

    {:ok, work_item} =
      ControlPlane.create_work_item(%{
        project_id: project.id,
        tracker_kind: :linear,
        external_id: "credential-external-#{suffix}",
        identifier: "CRED-#{suffix}",
        title: "Credential test",
        state: "Todo"
      })

    credential = "worker-credential-#{suffix}-#{String.duplicate("c", 40)}"

    {:ok, worker} =
      ControlPlane.register_worker(%{
        name: "credential-worker-#{suffix}",
        host: "test-host-#{suffix}",
        platform: "linux",
        status: :online,
        draining: false,
        registered_credential_generation: 1,
        capabilities: ["test"],
        repository_ids: [repository.id],
        credential: credential
      })

    {:ok, job} =
      ControlPlane.enqueue_job(%{
        work_item_id: work_item.id,
        repository_id: repository.id,
        assigned_worker_id: if(kind in [:merge, :deploy, :destructive, :secret_change], do: worker.id, else: nil),
        kind: kind,
        payload: %{"prompt" => "test"},
        required_capabilities: ["test"]
      })

    if kind in [:merge, :deploy, :destructive, :secret_change] do
      assert {:ok, approval} =
               ControlPlane.request_approval(%{
                 job_id: job.id,
                 requested_by: "test-operator",
                 reason: "exercise the protected credential boundary"
               })

      assert {:ok, _approved} =
               ControlPlane.decide_approval(approval.id, :approved, %{
                 decided_by: "test-owner"
               })
    end

    assert {:ok, claim} =
             ControlPlane.claim_next_job(
               worker.id,
               worker.credential_generation,
               "worker:#{worker.id}"
             )

    %{
      claim: claim,
      github_repository_id: suffix,
      repository_name: repository_name,
      worker: worker
    }
  end

  defp github_client(request_fun) do
    private_key = :public_key.generate_key({:rsa, 2048, 65_537})
    pem_entry = :public_key.pem_entry_encode(:RSAPrivateKey, private_key)
    private_key_pem = [pem_entry] |> :public_key.pem_encode() |> IO.iodata_to_binary()

    Client.new(
      app_id: "Iv1.client-id",
      installation_id: 123,
      private_key_pem: private_key_pem,
      request_fun: request_fun
    )
  end
end
