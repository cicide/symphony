defmodule SymphonyElixir.WorkerControllerTest do
  use SymphonyElixir.DataCase, async: false

  import ExUnit.CaptureLog
  import Phoenix.ConnTest

  alias Ecto.Adapters.SQL
  alias SymphonyElixir.ControlPlane
  alias SymphonyElixir.ControlPlane.CoordinationContext
  alias SymphonyElixir.ControlPlane.Job
  alias SymphonyElixir.ControlPlane.Message
  alias SymphonyElixir.ControlPlane.OutboxEvent
  alias SymphonyElixir.ControlPlane.Run
  alias SymphonyElixir.ControlPlane.RunEvent
  alias SymphonyElixir.ControlPlane.Worker
  alias SymphonyElixirWeb.Endpoint
  alias SymphonyElixirWeb.WorkerAuth
  alias SymphonyElixirWeb.WorkerController
  alias SymphonyElixirWeb.WorkerProtocol

  @endpoint Endpoint

  defmodule CredentialIssuerStub do
    @moduledoc false

    alias SymphonyElixir.GitHubApp.CredentialBroker.Credential

    def issue(run_id, worker_id, credential_generation, lease_token, fencing_token, purpose) do
      recipient = Application.fetch_env!(:symphony_elixir, :credential_issuer_test_pid)

      send(
        recipient,
        {:credential_requested, run_id, worker_id, credential_generation, lease_token, fencing_token, purpose}
      )

      {:ok,
       %Credential{
         username: "x-access-token",
         password: "github-worker-token-not-logged",
         expires_at: "2026-08-24T13:00:00Z"
       }}
    end
  end

  defmodule RateLimitedCredentialIssuerStub do
    @moduledoc false

    def issue(
          _run_id,
          _worker_id,
          _credential_generation,
          _lease_token,
          _fencing_token,
          _purpose
        ),
        do: {:error, {:repository_credential_rate_limited, 37}}
  end

  defmodule MisconfiguredCredentialIssuerStub do
    @moduledoc false

    def issue(
          _run_id,
          _worker_id,
          _credential_generation,
          _lease_token,
          _fencing_token,
          _purpose
        ),
        do: {:error, {:repository_credential_configuration_error, :github_permission_scope_mismatch}}
  end

  setup do
    if is_nil(Process.whereis(Endpoint)) do
      start_supervised!(Endpoint)
    end

    fixture_graph()
  end

  test "unauthenticated worker requests never log body or bearer credential values", graph do
    body_secret = "ghs_#{String.duplicate("u", 40)}"
    invalid_bearer = "symw_v1_#{String.duplicate("v", 64)}"
    registration = Map.put(registration_body(graph.suffix), "version", body_secret)

    log =
      capture_log([level: :debug], fn ->
        assert_error(
          request(:put, "/api/v1/worker/registration", registration, invalid_bearer),
          401,
          "unauthorized"
        )
      end)

    refute log =~ body_secret
    refute log =~ invalid_bearer
  end

  test "authenticated validation failures never log body or bearer credential values", graph do
    body_secret = "ghs_#{String.duplicate("a", 40)}"
    registration = Map.put(registration_body(graph.suffix), "version", body_secret)

    log =
      capture_log([level: :debug], fn ->
        assert_error(
          request(:put, "/api/v1/worker/registration", registration, graph.credential),
          422,
          "invalid_request"
        )
      end)

    refute log =~ body_secret
    refute log =~ graph.credential
  end

  test "registration negotiates protocol v1 and updates only the authenticated worker", graph do
    registration = registration_body(graph.suffix)

    conn = request(:put, "/api/v1/worker/registration", registration, graph.credential)

    assert %{
             "workerId" => graph.worker.id,
             "heartbeatIntervalSeconds" => 15,
             "leaseDurationSeconds" => 60
           } == json_response(conn, 200)

    registered = Repo.get!(Worker, graph.worker.id)
    assert registered.name == graph.worker.name
    assert registered.platform == "darwin"
    assert registered.status == :online
    assert registered.capabilities == ["ios", "xcode"]
    assert registered.max_concurrency == 1
    assert registered.metadata["architecture"] == "arm64"
    assert registered.metadata["protocol_version"] == 1
    assert registered.metadata["worker_version"] == "0.1.0"
    assert registered.credential_digest == graph.worker.credential_digest

    spoofed = Map.put(registration, "workerId", graph.other_worker.id)

    assert_error(
      request(:put, "/api/v1/worker/registration", spoofed, graph.credential),
      422,
      "invalid_request"
    )

    assert Repo.get!(Worker, graph.other_worker.id).name == graph.other_worker.name

    spoofed_generation = Map.put(registration, "credentialGeneration", 999)

    assert_error(
      request(:put, "/api/v1/worker/registration", spoofed_generation, graph.credential),
      422,
      "invalid_request"
    )

    mismatched = Map.put(registration, "capabilities", ["ios", "xcode", "deploy"])

    assert_error(
      request(:put, "/api/v1/worker/registration", mismatched, graph.credential),
      409,
      "worker_registration_mismatch"
    )

    unsupported = Map.put(registration, "protocolVersion", 2)

    assert_error(
      request(:put, "/api/v1/worker/registration", unsupported, graph.credential),
      422,
      "invalid_request"
    )
  end

  test "requests authenticated before rotation retain and enforce the observed generation", graph do
    job = enqueue_worker_job(graph)

    assert {:ok, operator_message} =
             ControlPlane.create_message(%{
               job_id: job.id,
               sender: "operator",
               recipient: "worker",
               kind: :coordination,
               body: "Do not acknowledge this from a stale request",
               payload: %{}
             })

    lease = claim!(graph)
    stale_conn = authenticated_worker_conn(graph.credential)

    assert stale_conn.assigns.worker_auth == %{
             worker_id: graph.worker.id,
             credential_generation: graph.worker.credential_generation
           }

    assert {:ok, %{worker: rotated, credential: replacement}} =
             ControlPlane.rotate_worker_credential(graph.worker.id, "owner@example.test")

    credentials = %{
      "run_id" => lease["runId"],
      "leaseToken" => lease["leaseToken"],
      "fencingToken" => lease["fencingToken"]
    }

    client_message_id = Ecto.UUID.generate()

    stale_responses = [
      WorkerController.registration(stale_conn, registration_body(graph.suffix)),
      WorkerController.heartbeat(stale_conn, %{"activeRunIds" => []}),
      WorkerController.claim(stale_conn, %{}),
      WorkerController.run_heartbeat(stale_conn, credentials),
      WorkerController.run_event(
        stale_conn,
        Map.put(credentials, "event", %{
          "sequence" => 1,
          "type" => "turn_completed",
          "occurredAt" => "2026-08-24T12:34:56Z",
          "payload" => %{"turn" => 1}
        })
      ),
      WorkerController.coordination_messages(stale_conn, credentials),
      WorkerController.create_coordination_message(
        stale_conn,
        Map.put(credentials, "message", %{
          "clientMessageId" => client_message_id,
          "kind" => "status",
          "body" => "Stale message"
        })
      ),
      WorkerController.acknowledge_coordination_messages(
        stale_conn,
        Map.put(credentials, "messageIds", [operator_message.id])
      ),
      WorkerController.repository_credentials(
        stale_conn,
        Map.put(credentials, "purpose", "fetch")
      ),
      WorkerController.complete(
        stale_conn,
        Map.put(credentials, "completion", %{"status" => "succeeded"})
      )
    ]

    Enum.each(stale_responses, fn conn ->
      assert_error(conn, 401, "worker_credential_stale")
      assert Plug.Conn.get_resp_header(conn, "www-authenticate") == ["Bearer"]
      response_body = conn.resp_body || ""
      refute response_body =~ graph.credential
      refute response_body =~ replacement
      refute response_body =~ Integer.to_string(rotated.credential_generation)
    end)

    persisted_worker = Repo.get!(Worker, graph.worker.id)
    assert persisted_worker.registered_credential_generation == graph.worker.credential_generation
    assert persisted_worker.credential_generation == rotated.credential_generation
    assert persisted_worker.draining

    assert %Job{
             status: :reconciliation_required,
             assigned_worker_id: nil,
             lease_token_digest: nil,
             last_error: "worker_credential_fenced_reconciliation_required"
           } = Repo.get!(Job, job.id)

    assert Repo.get!(Run, lease["runId"]).status == :canceled
    assert Repo.get!(Message, operator_message.id).read_at == nil
    assert Repo.get_by(Message, client_message_id: client_message_id) == nil

    worker_source = "worker:#{graph.worker.id}"
    run_id = lease["runId"]

    assert Repo.aggregate(
             from(event in RunEvent,
               where: event.run_id == ^run_id and event.source == ^worker_source
             ),
             :count
           ) == 0
  end

  test "worker heartbeat is authenticated and does not renew run leases", graph do
    heartbeat =
      request(:post, "/api/v1/worker/heartbeat", %{"activeRunIds" => []}, graph.credential)

    assert response(heartbeat, 204) == ""

    updated = Repo.get!(Worker, graph.worker.id)
    assert updated.status == :online
    assert %DateTime{} = updated.last_heartbeat_at

    spoofed = %{"activeRunIds" => [], "workerId" => graph.other_worker.id}

    assert_error(
      request(:post, "/api/v1/worker/heartbeat", spoofed, graph.credential),
      422,
      "invalid_request"
    )

    invalid_ids = %{"activeRunIds" => ["not-a-run-id"]}

    assert_error(
      request(:post, "/api/v1/worker/heartbeat", invalid_ids, graph.credential),
      422,
      "invalid_request"
    )
  end

  test "claim returns the camelCase TypeScript contract and 204 when no slot is available",
       graph do
    job = enqueue_worker_job(graph)

    claimed = request(:post, "/api/v1/worker/claims", %{}, graph.credential)
    assert Plug.Conn.get_resp_header(claimed, "cache-control") == ["no-store"]
    assert Plug.Conn.get_resp_header(claimed, "pragma") == ["no-cache"]
    body = json_response(claimed, 200)

    assert body["runId"]
    assert byte_size(body["leaseToken"]) >= 32
    assert body["fencingToken"] == 1
    assert body["leaseDurationMs"] == 60_000
    assert body["renewAfterMs"] == 20_000
    assert DateTime.from_iso8601(body["leaseExpiresAt"]) |> elem(0) == :ok

    assert Map.drop(body["job"], ["coordinationContext"]) == %{
             "id" => job.id,
             "prompt" => "Build the RoutePlanner iOS client",
             "workspaceKey" => "routeplanner-ios-#{graph.suffix}",
             "branch" => "codex/routeplanner-ios-#{graph.suffix}",
             "repository" => %{
               "cloneUrl" => graph.repository.clone_url,
               "defaultBranch" => "main",
               "baseSha" => String.duplicate("a", 40)
             },
             "codex" => %{
               "networkAccess" => false,
               "model" => "gpt-5.6-codex",
               "reasoningEffort" => "high"
             },
             "coordinationMessages" => []
           }

    assert body["job"]["coordinationContext"] == %{
             "candidateCount" => 0,
             "selectedCount" => 0,
             "omittedCount" => 0,
             "encodedBytes" => 2,
             "truncated" => false,
             "selection" => "newest-bounded-oldest-first-v1",
             "snapshotAt" => body["job"]["coordinationContext"]["snapshotAt"]
           }

    assert {:ok, _snapshot, 0} =
             DateTime.from_iso8601(body["job"]["coordinationContext"]["snapshotAt"])

    no_slot = request(:post, "/api/v1/worker/claims", %{}, graph.credential)
    assert response(no_slot, 204) == ""
  end

  test "claim response budget permits escaped prompts above 256 KiB and rejects an over-cap envelope",
       graph do
    prompt = String.duplicate("\"", 140_000)
    enqueue_worker_job(graph, prompt: prompt)

    claimed = request(:post, "/api/v1/worker/claims", %{}, graph.credential)
    assert claimed.status == 200
    assert byte_size(claimed.resp_body) > 256 * 1_024
    assert byte_size(claimed.resp_body) <= WorkerProtocol.maximum_claim_response_bytes()
    assert json_response(claimed, 200)["job"]["prompt"] == prompt

    empty_envelope_bytes = byte_size(Jason.encode!(%{"padding" => ""}))

    at_limit = %{
      "padding" =>
        String.duplicate(
          "x",
          WorkerProtocol.maximum_claim_response_bytes() - empty_envelope_bytes
        )
    }

    assert byte_size(Jason.encode!(at_limit)) == WorkerProtocol.maximum_claim_response_bytes()
    assert :ok = WorkerProtocol.validate_claim_response(at_limit)

    oversized = update_in(at_limit["padding"], &(&1 <> "x"))

    assert {:error, {:invalid_request, "claim response"}} =
             WorkerProtocol.validate_claim_response(oversized)
  end

  test "coordination messages are fenced, idempotent, and included in assignments", graph do
    job = enqueue_worker_job(graph)

    assert {:ok, operator_message} =
             ControlPlane.create_message(%{
               job_id: job.id,
               sender: "operator",
               recipient: "next-agent",
               kind: :coordination,
               body: "The service contract is pinned at commit #{String.duplicate("c", 40)}.",
               payload: %{}
             })

    lease = claim!(graph)

    assert [assignment_message] = lease["job"]["coordinationMessages"]
    assert assignment_message["id"] == operator_message.id
    assert assignment_message["body"] == operator_message.body
    assert assignment_message["sender"] == "operator"

    credentials = %{
      "leaseToken" => lease["leaseToken"],
      "fencingToken" => lease["fencingToken"]
    }

    base_path = "/api/v1/worker/runs/#{lease["runId"]}/messages"

    query =
      request(:post, base_path <> "/query", credentials, graph.credential)

    assert Plug.Conn.get_resp_header(query, "cache-control") == ["no-store"]
    assert [%{"id" => message_id}] = json_response(query, 200)["messages"]
    assert message_id == operator_message.id

    client_message_id = Ecto.UUID.generate()

    question =
      Map.merge(credentials, %{
        "message" => %{
          "clientMessageId" => client_message_id,
          "kind" => "question",
          "body" => "Should the iOS client preserve the existing route cache key?"
        }
      })

    created = request(:post, base_path, question, graph.credential)
    persisted_id = json_response(created, 201)["messageId"]
    assert Plug.Conn.get_resp_header(created, "cache-control") == ["no-store"]

    retried = request(:post, base_path, question, graph.credential)
    assert json_response(retried, 201)["messageId"] == persisted_id

    conflicting = put_in(question, ["message", "body"], "A different question")

    assert_error(
      request(:post, base_path, conflicting, graph.credential),
      409,
      "message_idempotency_conflict"
    )

    persisted = Repo.get!(Message, persisted_id)
    assert persisted.job_id == job.id
    assert persisted.run_id == lease["runId"]
    assert persisted.sender == "worker:#{graph.worker.id}"
    assert persisted.recipient == "operator"
    assert persisted.client_message_id == client_message_id

    assert Repo.get_by!(OutboxEvent, idempotency_key: "message:#{persisted.id}:created")

    acknowledgement = Map.put(credentials, "messageIds", [operator_message.id])

    assert response(
             request(
               :post,
               base_path <> "/acknowledge",
               acknowledgement,
               graph.credential
             ),
             204
           ) == ""

    assert %DateTime{} = Repo.get!(Message, operator_message.id).read_at

    secret_message =
      put_in(
        question,
        ["message"],
        %{
          "clientMessageId" => Ecto.UUID.generate(),
          "kind" => "status",
          "body" => "token=ghp_#{String.duplicate("a", 30)}"
        }
      )

    assert_error(request(:post, base_path, secret_message, graph.credential), 422, "invalid_request")
  end

  test "coordination context is paged oldest-first without hiding messages beyond the claim page", graph do
    job = enqueue_worker_job(graph)

    message_ids =
      Enum.map(1..51, fn index ->
        assert {:ok, message} =
                 ControlPlane.create_message(%{
                   job_id: job.id,
                   sender: "operator",
                   recipient: "next-agent",
                   kind: :coordination,
                   body: "Ordered coordination message #{String.pad_leading(Integer.to_string(index), 2, "0")}",
                   payload: %{"index" => index}
                 })

        message.id
      end)

    lease = claim!(graph)
    first_page = lease["job"]["coordinationMessages"]
    cursor = lease["job"]["coordinationNextAfterMessageId"]

    assert length(first_page) == 50
    assert cursor == List.last(first_page)["id"]

    response =
      request(
        :post,
        "/api/v1/worker/runs/#{lease["runId"]}/messages/query",
        %{
          "leaseToken" => lease["leaseToken"],
          "fencingToken" => lease["fencingToken"],
          "afterMessageId" => cursor
        },
        graph.credential
      )
      |> json_response(200)

    assert response["nextAfterMessageId"] == nil
    assert Enum.map(first_page ++ response["messages"], & &1["id"]) == message_ids

    assert Enum.map(first_page ++ response["messages"], & &1["payload"]["index"]) ==
             Enum.to_list(1..51)
  end

  test "coordination manifest selects the newest one hundred messages and presents them oldest-first", graph do
    job = enqueue_worker_job(graph)

    messages =
      Enum.map(1..101, fn index ->
        assert {:ok, message} =
                 ControlPlane.create_message(%{
                   job_id: job.id,
                   sender: "operator",
                   recipient: "next-agent",
                   kind: :coordination,
                   body: "Bounded message #{String.pad_leading(Integer.to_string(index), 3, "0")}",
                   payload: %{"index" => index}
                 })

        message
      end)

    lease = claim!(graph)
    context = lease["job"]["coordinationContext"]
    first_page = lease["job"]["coordinationMessages"]

    assert context["candidateCount"] == 101
    assert context["selectedCount"] == 100
    assert context["omittedCount"] == 1
    assert context["truncated"]
    assert length(first_page) == 50

    second_page =
      request(
        :post,
        "/api/v1/worker/runs/#{lease["runId"]}/messages/query",
        %{
          "leaseToken" => lease["leaseToken"],
          "fencingToken" => lease["fencingToken"],
          "afterMessageId" => lease["job"]["coordinationNextAfterMessageId"]
        },
        graph.credential
      )
      |> json_response(200)

    projected = first_page ++ second_page["messages"]
    assert Enum.map(projected, & &1["id"]) == Enum.map(tl(messages), & &1.id)
    assert Enum.map(projected, & &1["payload"]["index"]) == Enum.to_list(2..101)
    assert byte_size(Jason.encode!(projected)) == context["encodedBytes"]
    assert context["encodedBytes"] <= 65_536
  end

  test "coordination manifest applies the exact UTF-8 JSON byte budget", graph do
    job = enqueue_worker_job(graph)

    Enum.each(1..24, fn index ->
      assert {:ok, _message} =
               ControlPlane.create_message(%{
                 job_id: job.id,
                 sender: "operator",
                 recipient: "next-agent",
                 kind: :coordination,
                 body: "#{index}:#{String.duplicate("界\\\"", 600)}",
                 payload: %{"index" => index, "emoji" => "🛣️"}
               })
    end)

    lease = claim!(graph)
    context = lease["job"]["coordinationContext"]
    first_page = lease["job"]["coordinationMessages"]

    remaining =
      case lease["job"]["coordinationNextAfterMessageId"] do
        nil ->
          []

        cursor ->
          request(
            :post,
            "/api/v1/worker/runs/#{lease["runId"]}/messages/query",
            %{
              "leaseToken" => lease["leaseToken"],
              "fencingToken" => lease["fencingToken"],
              "afterMessageId" => cursor
            },
            graph.credential
          )
          |> json_response(200)
          |> Map.fetch!("messages")
      end

    projected = first_page ++ remaining
    assert context["candidateCount"] == 24
    assert context["selectedCount"] == length(projected)
    assert context["omittedCount"] > 0
    assert byte_size(Jason.encode!(projected)) == context["encodedBytes"]
    assert context["encodedBytes"] <= 65_536

    [next_older | _] = Enum.drop(Enum.to_list(1..24), context["omittedCount"] - 1)

    candidate =
      [
        %{
          "id" => Ecto.UUID.generate(),
          "jobId" => job.id,
          "sender" => "operator",
          "kind" => "coordination",
          "body" => "#{next_older}:#{String.duplicate("界\\\"", 600)}",
          "payload" => %{"index" => next_older, "emoji" => "🛣️"},
          "insertedAt" => List.first(projected)["insertedAt"]
        }
      ] ++ projected

    assert byte_size(Jason.encode!(candidate)) > 65_536
  end

  test "a run manifest is immutable after claim and expiration requires reconciliation", graph do
    job = enqueue_worker_job(graph)

    assert {:ok, first} =
             ControlPlane.create_message(%{
               job_id: job.id,
               sender: "operator",
               recipient: "next-agent",
               kind: :coordination,
               body: "Context committed before claim",
               payload: %{}
             })

    first_lease = claim!(graph)

    assert {:ok, later} =
             ControlPlane.create_message(%{
               job_id: job.id,
               sender: "operator",
               recipient: "next-agent",
               kind: :coordination,
               body: "Context committed after claim",
               payload: %{}
             })

    first_query =
      request(
        :post,
        "/api/v1/worker/runs/#{first_lease["runId"]}/messages/query",
        %{
          "leaseToken" => first_lease["leaseToken"],
          "fencingToken" => first_lease["fencingToken"]
        },
        graph.credential
      )
      |> json_response(200)

    assert Enum.map(first_query["messages"], & &1["id"]) == [first.id]

    Repo.get!(Job, job.id)
    |> Job.changeset(%{lease_expires_at: DateTime.add(DateTime.utc_now(), -1, :second)})
    |> Repo.update!()

    assert response(request(:post, "/api/v1/worker/claims", %{}, graph.credential), 204) == ""

    assert %Job{
             status: :reconciliation_required,
             last_error: "lease_expired_reconciliation_required"
           } = Repo.get!(Job, job.id)

    assert %Run{
             id: expired_run_id,
             status: :timed_out,
             coordination_context_manifest: %{"messageIds" => [first_message_id]}
           } = Repo.get!(Run, first_lease["runId"])

    assert expired_run_id == first_lease["runId"]
    assert first_message_id == first.id
    refute first_message_id == later.id
    assert Repo.aggregate(from(run in Run, where: run.job_id == ^job.id), :count) == 1
  end

  test "coordination manifest v2 rejects same-size content and hidden-recipient mutations", graph do
    job = enqueue_worker_job(graph)

    assert {:ok, message} =
             ControlPlane.create_message(%{
               job_id: job.id,
               sender: "operator",
               recipient: "next-agent",
               kind: :coordination,
               body: "alpha-body",
               payload: %{"state" => "alpha"}
             })

    snapshot_at = DateTime.add(DateTime.utc_now(), 1, :second)

    mutations = [
      {:body, "bravo-body"},
      {:payload, %{"state" => "bravo"}},
      # Recipient is hidden from the worker projection, so changing between two
      # visible recipients leaves the projected JSON byte-for-byte identical.
      {:recipient, "worker"}
    ]

    Enum.each(mutations, fn {field, replacement} ->
      Message
      |> where([candidate], candidate.id == ^message.id)
      |> Repo.update_all(set: [body: "alpha-body", payload: %{"state" => "alpha"}, recipient: "next-agent"])

      assert {:ok, manifest} = CoordinationContext.worker_manifest(job.id, snapshot_at)
      assert manifest["version"] == 2
      assert Regex.match?(~r/\A[a-f0-9]{64}\z/, manifest["integrityDigest"])

      Message
      |> where([candidate], candidate.id == ^message.id)
      |> Repo.update_all(set: [{field, replacement}])

      assert {:error, :invalid_coordination_context} =
               CoordinationContext.worker_page(manifest, nil, 50)
    end)
  end

  test "coordination projection rechecks complete stored messages for secret material", graph do
    job = enqueue_worker_job(graph)
    safe_body = String.duplicate("x", 44)
    secret_body = "ghp_#{String.duplicate("s", 40)}"
    assert byte_size(safe_body) == byte_size(secret_body)

    assert {:ok, message} =
             ControlPlane.create_message(%{
               job_id: job.id,
               sender: "operator",
               recipient: "next-agent",
               kind: :coordination,
               body: safe_body,
               payload: %{}
             })

    assert {:ok, manifest} =
             CoordinationContext.worker_manifest(job.id, DateTime.add(DateTime.utc_now(), 1, :second))

    Message
    |> where([candidate], candidate.id == ^message.id)
    |> Repo.update_all(set: [body: secret_body])

    assert {:error, :secret_material} = CoordinationContext.worker_page(manifest, nil, 50)
  end

  test "claim terminally rejects post-manifest digest and secret mutations", graph do
    safe_secret_body = String.duplicate("x", 44)
    secret_body = "ghp_#{String.duplicate("s", 40)}"

    mutations = [
      {"alpha-body", "bravo-body"},
      {safe_secret_body, secret_body}
    ]

    Enum.each(mutations, fn {original_body, replacement_body} ->
      job = enqueue_worker_job(graph)

      assert {:ok, message} =
               ControlPlane.create_message(%{
                 job_id: job.id,
                 sender: "operator",
                 recipient: "next-agent",
                 kind: :coordination,
                 body: original_body,
                 payload: %{}
               })

      install_post_manifest_message_mutation!(job.id, message.id, replacement_body)

      claimed = request(:post, "/api/v1/worker/claims", %{}, graph.credential)
      assert_error(claimed, 422, "invalid_request")
      refute claimed.resp_body =~ replacement_body

      run = Repo.get_by!(Run, job_id: job.id)
      persisted_job = Repo.get!(Job, job.id)

      assert run.status == :failed
      assert run.error == "invalid worker assignment"
      assert run.metadata["failure_class"] == "invalid_worker_assignment"
      assert %DateTime{} = run.finished_at
      assert persisted_job.status == :failed
      assert persisted_job.last_error == "invalid worker assignment"
      assert persisted_job.lease_owner == nil
      assert persisted_job.lease_expires_at == nil
      assert persisted_job.lease_token_digest == nil
    end)
  end

  test "mixed acknowledgement with a post-claim message rolls back atomically", graph do
    job = enqueue_worker_job(graph)

    assert {:ok, selected} =
             ControlPlane.create_message(%{
               job_id: job.id,
               sender: "operator",
               recipient: "next-agent",
               kind: :coordination,
               body: "Selected before claim",
               payload: %{}
             })

    lease = claim!(graph)

    assert {:ok, foreign} =
             ControlPlane.create_message(%{
               job_id: job.id,
               sender: "operator",
               recipient: "next-agent",
               kind: :coordination,
               body: "Not selected by this run",
               payload: %{}
             })

    assert_error(
      request(
        :post,
        "/api/v1/worker/runs/#{lease["runId"]}/messages/query",
        %{
          "leaseToken" => lease["leaseToken"],
          "fencingToken" => lease["fencingToken"],
          "afterMessageId" => foreign.id
        },
        graph.credential
      ),
      422,
      "invalid_request"
    )

    assert {:error, :invalid_coordination_message_ids} =
             ControlPlane.acknowledge_coordination_messages(
               lease["runId"],
               graph.worker.id,
               graph.worker.credential_generation,
               lease["leaseToken"],
               lease["fencingToken"],
               [selected.id, foreign.id]
             )

    assert is_nil(Repo.get!(Message, selected.id).read_at)
    assert is_nil(Repo.get!(Message, foreign.id).read_at)
  end

  test "run heartbeat requires authenticated ownership plus the current token and fencing value",
       graph do
    enqueue_worker_job(graph)
    lease = claim!(graph)

    mutation = %{
      "leaseToken" => lease["leaseToken"],
      "fencingToken" => lease["fencingToken"]
    }

    path = "/api/v1/worker/runs/#{lease["runId"]}/heartbeat"

    assert_error(request(:post, path, mutation, graph.other_credential), 409, "lease_lost")

    stale_fence = Map.update!(mutation, "fencingToken", &(&1 + 1))
    assert_error(request(:post, path, stale_fence, graph.credential), 409, "lease_lost")

    renewed = request(:post, path, mutation, graph.credential) |> json_response(200)
    assert renewed["leaseDurationMs"] == 60_000
    assert renewed["renewAfterMs"] == 20_000
    assert DateTime.from_iso8601(renewed["leaseExpiresAt"]) |> elem(0) == :ok

    lease["runId"]
    |> then(&Repo.get!(Run, &1))
    |> then(&Repo.get!(Job, &1.job_id))
    |> Ecto.Changeset.change(lease_expires_at: DateTime.add(DateTime.utc_now(), -1, :second))
    |> Repo.update!()

    assert_error(request(:post, path, mutation, graph.credential), 410, "lease_expired")
  end

  test "an expired run cannot mutate a job that now requires reconciliation", graph do
    job = enqueue_worker_job(graph)
    old_lease = claim!(graph)

    job
    |> Repo.reload!()
    |> Ecto.Changeset.change(lease_expires_at: DateTime.add(DateTime.utc_now(), -1, :second))
    |> Repo.update!()

    assert response(request(:post, "/api/v1/worker/claims", %{}, graph.credential), 204) == ""

    assert %Job{
             status: :reconciliation_required,
             last_error: "lease_expired_reconciliation_required"
           } = Repo.get!(Job, job.id)

    assert %Run{status: :timed_out} = Repo.get!(Run, old_lease["runId"])
    assert Repo.aggregate(from(run in Run, where: run.job_id == ^job.id), :count) == 1

    stale_path = "/api/v1/worker/runs/#{old_lease["runId"]}/heartbeat"

    expired_credentials = %{
      "leaseToken" => old_lease["leaseToken"],
      "fencingToken" => old_lease["fencingToken"]
    }

    assert_error(request(:post, stale_path, expired_credentials, graph.credential), 409, "lease_lost")
  end

  test "worker event source sequences are durable and idempotent per run", graph do
    enqueue_worker_job(graph)
    lease = claim!(graph)
    path = "/api/v1/worker/runs/#{lease["runId"]}/events"

    event = %{
      "leaseToken" => lease["leaseToken"],
      "fencingToken" => lease["fencingToken"],
      "event" => %{
        "sequence" => 1,
        "type" => "turn_completed",
        "occurredAt" => "2026-08-24T12:34:56.123456Z",
        "payload" => %{"turn" => 1}
      }
    }

    assert response(request(:post, path, event, graph.credential), 204) == ""
    assert response(request(:post, path, event, graph.credential), 204) == ""

    worker_source = "worker:#{graph.worker.id}"

    assert Repo.aggregate(
             from(stored in RunEvent,
               where: stored.run_id == ^lease["runId"] and stored.source == ^worker_source
             ),
             :count
           ) == 1

    conflict = put_in(event, ["event", "payload", "turn"], 2)
    assert_error(request(:post, path, conflict, graph.credential), 409, "lease_lost")

    invalid_type = put_in(event, ["event", "type"], "arbitrary_event")
    assert_error(request(:post, path, invalid_type, graph.credential), 422, "invalid_request")
  end

  test "repository credentials are issued on demand for the authenticated fenced run", graph do
    previous_issuer = Application.get_env(:symphony_elixir, :github_credential_issuer)
    previous_pid = Application.get_env(:symphony_elixir, :credential_issuer_test_pid)
    Application.put_env(:symphony_elixir, :github_credential_issuer, CredentialIssuerStub)
    Application.put_env(:symphony_elixir, :credential_issuer_test_pid, self())

    on_exit(fn ->
      restore_application_env(:github_credential_issuer, previous_issuer)
      restore_application_env(:credential_issuer_test_pid, previous_pid)
    end)

    enqueue_worker_job(graph)
    lease = claim!(graph)
    path = "/api/v1/worker/runs/#{lease["runId"]}/repository-credentials"

    request_body = %{
      "leaseToken" => lease["leaseToken"],
      "fencingToken" => lease["fencingToken"],
      "purpose" => "fetch"
    }

    conn = request(:post, path, request_body, graph.credential)
    response = json_response(conn, 200)

    assert Plug.Conn.get_resp_header(conn, "cache-control") == ["no-store"]
    assert Plug.Conn.get_resp_header(conn, "pragma") == ["no-cache"]

    assert response == %{
             "username" => "x-access-token",
             "password" => "github-worker-token-not-logged",
             "expiresAt" => "2026-08-24T13:00:00Z"
           }

    run_id = lease["runId"]
    worker_id = graph.worker.id
    lease_token = lease["leaseToken"]
    fencing_token = lease["fencingToken"]

    credential_generation = graph.worker.credential_generation

    expected_request =
      {:credential_requested, run_id, worker_id, credential_generation, lease_token, fencing_token, :fetch}

    assert_receive ^expected_request

    assert_error(
      request(:post, path, Map.put(request_body, "purpose", "admin"), graph.credential),
      422,
      "invalid_request"
    )
  end

  test "repository credential rate limits return 429 with Retry-After", graph do
    previous_issuer = Application.get_env(:symphony_elixir, :github_credential_issuer)

    Application.put_env(
      :symphony_elixir,
      :github_credential_issuer,
      RateLimitedCredentialIssuerStub
    )

    on_exit(fn -> restore_application_env(:github_credential_issuer, previous_issuer) end)

    enqueue_worker_job(graph)
    lease = claim!(graph)
    path = "/api/v1/worker/runs/#{lease["runId"]}/repository-credentials"

    conn =
      request(
        :post,
        path,
        %{
          "leaseToken" => lease["leaseToken"],
          "fencingToken" => lease["fencingToken"],
          "purpose" => "fetch"
        },
        graph.credential
      )

    assert_error(conn, 429, "repository_credential_rate_limited")
    assert Plug.Conn.get_resp_header(conn, "retry-after") == ["37"]
  end

  test "repository credential configuration failures are non-retryable", graph do
    previous_issuer = Application.get_env(:symphony_elixir, :github_credential_issuer)

    Application.put_env(
      :symphony_elixir,
      :github_credential_issuer,
      MisconfiguredCredentialIssuerStub
    )

    on_exit(fn -> restore_application_env(:github_credential_issuer, previous_issuer) end)

    enqueue_worker_job(graph)
    lease = claim!(graph)
    path = "/api/v1/worker/runs/#{lease["runId"]}/repository-credentials"

    conn =
      request(
        :post,
        path,
        %{
          "leaseToken" => lease["leaseToken"],
          "fencingToken" => lease["fencingToken"],
          "purpose" => "fetch"
        },
        graph.credential
      )

    assert_error(conn, 424, "repository_credential_configuration_error")
  end

  test "completion is fenced by run and persists bounded result metadata", graph do
    job = enqueue_worker_job(graph)
    pull_request = %{"title" => "RoutePlanner iOS client", "body" => "Implements the iOS client."}
    job |> Job.changeset(%{payload: Map.put(job.payload, "pull_request", pull_request)}) |> Repo.update!()

    lease = claim!(graph)
    path = "/api/v1/worker/runs/#{lease["runId"]}/complete"

    completion = %{
      "leaseToken" => lease["leaseToken"],
      "fencingToken" => lease["fencingToken"],
      "completion" => %{
        "status" => "succeeded",
        "threadId" => "thread-routeplanner-ios",
        "headSha" => String.duplicate("b", 40),
        "finalResponse" => "Implemented and tested the iOS client.",
        "usage" => %{"input_tokens" => 1_200, "output_tokens" => 345}
      }
    }

    missing_head_sha = update_in(completion, ["completion"], &Map.delete(&1, "headSha"))

    assert_error(
      request(:post, path, missing_head_sha, graph.credential),
      422,
      "missing_completed_head_sha"
    )

    assert Repo.get!(Run, lease["runId"]).status == :running
    assert Repo.get!(Job, lease["job"]["id"]).status == :running

    assert response(request(:post, path, completion, graph.credential), 204) == ""

    run = Repo.get!(Run, lease["runId"])
    assert run.status == :succeeded
    assert run.codex_thread_id == "thread-routeplanner-ios"
    assert run.input_tokens == 1_200
    assert run.output_tokens == 345
    assert run.metadata["head_sha"] == String.duplicate("b", 40)
    assert run.metadata["final_response"] == "Implemented and tested the iOS client."

    job = Repo.get!(Job, run.job_id)
    assert job.status == :succeeded
    assert job.lease_token_digest == nil

    heartbeat_path = "/api/v1/worker/runs/#{lease["runId"]}/heartbeat"
    heartbeat = Map.take(completion, ["leaseToken", "fencingToken"])
    assert_error(request(:post, heartbeat_path, heartbeat, graph.credential), 409, "lease_lost")
  end

  test "completion redacts worker-reported secret material and still reaches a terminal state", graph do
    job = enqueue_worker_job(graph)
    lease = claim!(graph)
    path = "/api/v1/worker/runs/#{lease["runId"]}/complete"
    secret = "ghp_#{String.duplicate("s", 32)}"

    completion = %{
      "leaseToken" => lease["leaseToken"],
      "fencingToken" => lease["fencingToken"],
      "completion" => %{
        "status" => "failed",
        "error" => "worker failed while using #{secret}"
      }
    }

    assert {:ok, :failed, %{error: "worker_reported_error_redacted"}} =
             WorkerProtocol.completion(completion)

    conn = request(:post, path, completion, graph.credential)
    assert response(conn, 204) == ""
    refute (conn.resp_body || "") =~ secret

    run = Repo.get!(Run, lease["runId"])
    persisted_job = Repo.get!(Job, job.id)
    assert run.status == :failed
    assert run.error == "worker_reported_error_redacted"
    assert persisted_job.status == :failed
    assert persisted_job.last_error == "worker_reported_error_redacted"

    direct_job = enqueue_worker_job(graph)
    direct_lease = claim!(graph)

    assert {:ok, %{job: direct_completed_job, run: direct_completed_run}} =
             ControlPlane.finish_run(
               direct_lease["runId"],
               graph.worker.id,
               graph.worker.credential_generation,
               direct_lease["leaseToken"],
               direct_lease["fencingToken"],
               :failed,
               %{error: "control-plane bypass reported #{secret}"}
             )

    assert direct_completed_job.id == direct_job.id
    assert direct_completed_job.last_error == "worker_reported_error_redacted"
    assert direct_completed_run.error == "worker_reported_error_redacted"

    job_ids = [job.id, direct_job.id]

    persisted_wire =
      %{
        audit:
          Repo.all(
            from(event in SymphonyElixir.ControlPlane.AuditEvent,
              where: event.target_id in ^job_ids,
              select: %{action: event.action, metadata: event.metadata}
            )
          ),
        outbox:
          Repo.all(
            from(event in OutboxEvent,
              where: event.aggregate_id in ^job_ids,
              select: %{event_type: event.event_type, payload: event.payload}
            )
          )
      }
      |> Jason.encode!()

    refute persisted_wire =~ secret
  end

  defp fixture_graph do
    suffix = System.unique_integer([:positive])
    credential = "worker-primary-#{suffix}-#{String.duplicate("a", 40)}"
    other_credential = "worker-other-#{suffix}-#{String.duplicate("b", 40)}"

    {:ok, project} =
      ControlPlane.create_project(%{
        name: "Worker API #{suffix}",
        slug: "worker-api-#{suffix}"
      })

    {:ok, repository} =
      ControlPlane.create_repository(%{
        project_id: project.id,
        provider: :github,
        full_name: "owner/worker-api-#{suffix}",
        github_repository_id: suffix,
        clone_url: "https://github.com/owner/worker-api-#{suffix}.git"
      })

    {:ok, work_item} =
      ControlPlane.create_work_item(%{
        project_id: project.id,
        tracker_kind: :linear,
        external_id: "worker-external-#{suffix}",
        identifier: "WORKER-#{suffix}",
        title: "Build worker API",
        state: "Todo"
      })

    {:ok, worker} =
      ControlPlane.register_worker(%{
        name: "provisioned-worker-#{suffix}",
        host: "macbook-#{suffix}",
        platform: "darwin",
        status: :online,
        draining: false,
        registered_credential_generation: 1,
        capabilities: ["ios", "xcode"],
        repository_ids: [repository.id],
        max_concurrency: 1,
        credential: credential
      })

    {:ok, other_worker} =
      ControlPlane.register_worker(%{
        name: "other-worker-#{suffix}",
        host: "windows-#{suffix}",
        platform: "win32",
        status: :online,
        draining: false,
        registered_credential_generation: 1,
        capabilities: ["ios", "xcode"],
        repository_ids: [repository.id],
        credential: other_credential
      })

    {:ok,
     %{
       suffix: suffix,
       repository: repository,
       work_item: work_item,
       worker: worker,
       other_worker: other_worker,
       credential: credential,
       other_credential: other_credential
     }}
  end

  defp enqueue_worker_job(graph, opts \\ []) do
    prompt = Keyword.get(opts, :prompt, "Build the RoutePlanner iOS client")

    {:ok, job} =
      ControlPlane.enqueue_job(%{
        work_item_id: graph.work_item.id,
        repository_id: graph.repository.id,
        kind: :agent,
        required_capabilities: ["ios", "xcode"],
        payload: %{
          "prompt" => prompt,
          "workspaceKey" => "routeplanner-ios-#{graph.suffix}",
          "branch" => "codex/routeplanner-ios-#{graph.suffix}",
          "baseSha" => String.duplicate("a", 40),
          "codex" => %{
            "networkAccess" => false,
            "model" => "gpt-5.6-codex",
            "reasoningEffort" => "high"
          }
        }
      })

    job
  end

  defp claim!(graph) do
    graph
    |> then(&request(:post, "/api/v1/worker/claims", %{}, &1.credential))
    |> json_response(200)
  end

  # The claim action snapshots its manifest and renders the first page in one
  # synchronous request. A transaction-local trigger gives this endpoint test a
  # deterministic mutation point after the run (and its manifest) is inserted
  # but before the controller reloads the first context page.
  defp install_post_manifest_message_mutation!(job_id, message_id, replacement_body) do
    suffix = System.unique_integer([:positive])
    function_name = "test_claim_context_mutation_#{suffix}"
    trigger_name = "test_claim_context_mutation_trigger_#{suffix}"
    job_literal = sql_literal(job_id)
    message_literal = sql_literal(message_id)
    body_literal = sql_literal(replacement_body)

    SQL.query!(
      Repo,
      """
      CREATE FUNCTION #{function_name}() RETURNS trigger
      LANGUAGE plpgsql
      AS $function$
      BEGIN
        IF NEW.job_id = #{job_literal}::uuid THEN
          UPDATE messages SET body = #{body_literal} WHERE id = #{message_literal}::uuid;
        END IF;

        RETURN NEW;
      END;
      $function$
      """,
      []
    )

    SQL.query!(
      Repo,
      """
      CREATE TRIGGER #{trigger_name}
      AFTER INSERT ON runs
      FOR EACH ROW EXECUTE FUNCTION #{function_name}()
      """,
      []
    )
  end

  defp sql_literal(value) when is_binary(value) do
    "'#{String.replace(value, "'", "''")}'"
  end

  defp registration_body(suffix) do
    %{
      "protocolVersion" => 1,
      "name" => "provisioned-worker-#{suffix}",
      "platform" => "darwin",
      "architecture" => "arm64",
      "capabilities" => ["ios", "xcode"],
      "maxConcurrency" => 1,
      "version" => "0.1.0"
    }
  end

  defp request(method, path, body, credential) do
    build_conn()
    |> Plug.Conn.put_req_header("accept", "application/json")
    |> Plug.Conn.put_req_header("content-type", "application/json")
    |> Plug.Conn.put_req_header("authorization", "Bearer #{credential}")
    |> dispatch(@endpoint, method, path, Jason.encode!(body))
  end

  defp authenticated_worker_conn(credential) do
    Plug.Test.conn(:get, "/api/v1/worker/heartbeat")
    |> Plug.Conn.put_req_header("authorization", "Bearer #{credential}")
    |> WorkerAuth.call([])
  end

  defp assert_error(conn, status, code) do
    assert %{"error" => %{"code" => ^code, "message" => message}} = json_response(conn, status)
    assert is_binary(message)
    assert byte_size(message) <= 200
  end

  defp restore_application_env(key, nil), do: Application.delete_env(:symphony_elixir, key)
  defp restore_application_env(key, value), do: Application.put_env(:symphony_elixir, key, value)
end
