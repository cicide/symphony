defmodule SymphonyElixir.ControlPlane.OperatorMessageTest do
  use SymphonyElixir.DataCase, async: false

  import Ecto.Query
  import ExUnit.CaptureLog
  import Plug.Conn
  import Plug.Test

  alias SymphonyElixir.ControlPlane
  alias SymphonyElixir.ControlPlane.AuditEvent
  alias SymphonyElixir.ControlPlane.Message
  alias SymphonyElixir.ControlPlane.OutboxEvent
  alias SymphonyElixirWeb.ControlPlaneDashboardController
  alias SymphonyElixirWeb.Endpoint

  setup do
    previous_auth = Application.get_env(:symphony_elixir, :operator_auth)

    Application.put_env(:symphony_elixir, :operator_auth,
      enabled: true,
      username: "owner@example.test",
      password: "correct horse battery staple"
    )

    if is_nil(Process.whereis(Endpoint)), do: start_supervised!(Endpoint)

    on_exit(fn ->
      if is_nil(previous_auth),
        do: Application.delete_env(:symphony_elixir, :operator_auth),
        else: Application.put_env(:symphony_elixir, :operator_auth, previous_auth)
    end)

    :ok
  end

  test "operator messages are durable, idempotent, bounded, and secret-free" do
    job = fixture_job()
    client_message_id = Ecto.UUID.generate()

    assert {:ok, message} =
             ControlPlane.create_operator_coordination_message(
               job.id,
               "owner@example.test",
               client_message_id,
               "Continue from the service contract in commit abc123."
             )

    assert message.job_id == job.id
    assert message.run_id == nil
    assert message.sender == "owner@example.test"
    assert message.recipient == "next-agent"
    assert message.kind == :coordination
    assert message.client_message_id == client_message_id

    assert {:ok, retried} =
             ControlPlane.create_operator_coordination_message(
               job.id,
               "owner@example.test",
               client_message_id,
               "Continue from the service contract in commit abc123."
             )

    assert retried.id == message.id

    assert Repo.aggregate(
             from(event in AuditEvent,
               where: event.target_id == ^message.id and event.action == "message.created"
             ),
             :count
           ) == 1

    assert Repo.aggregate(
             from(event in OutboxEvent,
               where: event.idempotency_key == ^"message:#{message.id}:created"
             ),
             :count
           ) == 1

    assert {:error, :message_idempotency_conflict} =
             ControlPlane.create_operator_coordination_message(
               job.id,
               "owner@example.test",
               client_message_id,
               "Different content"
             )

    secret = "sk-" <> String.duplicate("s", 32)

    assert {:error, :secret_material} =
             ControlPlane.create_operator_coordination_message(
               job.id,
               "owner@example.test",
               Ecto.UUID.generate(),
               "Do not persist #{secret}"
             )

    refute Repo.exists?(from(stored in Message, where: stored.body == ^"Do not persist #{secret}"))

    agent_job = Repo.preload(job, [:work_item, :repository])

    assert {:ok, notification_job} =
             ControlPlane.enqueue_job(%{
               work_item_id: agent_job.work_item.id,
               repository_id: agent_job.repository.id,
               kind: :notification,
               payload: %{}
             })

    assert {:error, :job_not_messageable} =
             ControlPlane.create_operator_coordination_message(
               notification_job.id,
               "owner@example.test",
               Ecto.UUID.generate(),
               "This must not be accepted."
             )
  end

  test "operator inbox acknowledgment is idempotent and cannot acknowledge next-agent context" do
    job = fixture_job()

    assert {:ok, inbox_message} =
             ControlPlane.create_message(%{
               job_id: job.id,
               sender: "worker:test",
               recipient: "operator",
               kind: :question,
               body: "Which simulator should I use?",
               payload: %{}
             })

    assert {:ok, acknowledged} =
             ControlPlane.acknowledge_operator_message(inbox_message.id, "owner@example.test")

    assert %DateTime{} = acknowledged.read_at
    assert %DateTime{} = acknowledged.delivered_at

    assert {:ok, retried} =
             ControlPlane.acknowledge_operator_message(inbox_message.id, "owner@example.test")

    assert retried.read_at == acknowledged.read_at

    assert Repo.aggregate(
             from(event in AuditEvent,
               where:
                 event.target_id == ^inbox_message.id and
                   event.action == "message.acknowledged"
             ),
             :count
           ) == 1

    assert {:ok, next_agent_message} =
             ControlPlane.create_operator_coordination_message(
               job.id,
               "owner@example.test",
               Ecto.UUID.generate(),
               "Next agent only"
             )

    assert {:error, :message_not_operator_targeted} =
             ControlPlane.acknowledge_operator_message(
               next_agent_message.id,
               "owner@example.test"
             )
  end

  test "dashboard actions use server-bound identity and fixed validation errors" do
    job = fixture_job()
    client_message_id = Ecto.UUID.generate()

    posted =
      operator_conn(:post, "/control-plane/jobs/#{job.id}/messages")
      |> ControlPlaneDashboardController.post_coordination_message(%{
        "job_id" => job.id,
        "operator" => "attacker",
        "message" => %{
          "client_message_id" => client_message_id,
          "body" => "Use the checked service schema."
        }
      })

    assert posted.status == 302
    stored = Repo.get_by!(Message, client_message_id: client_message_id)
    assert stored.sender == "owner@example.test"

    invalid =
      operator_conn(:post, "/control-plane/jobs/not-a-uuid/messages")
      |> ControlPlaneDashboardController.post_coordination_message(%{
        "job_id" => "not-a-uuid",
        "message" => %{
          "client_message_id" => Ecto.UUID.generate(),
          "body" => "Valid body"
        }
      })

    assert invalid.status == 400
    assert invalid.resp_body == "Invalid job identifier."

    secret = "sk-" <> String.duplicate("x", 32)

    rejected =
      operator_conn(:post, "/control-plane/jobs/#{job.id}/messages")
      |> ControlPlaneDashboardController.post_coordination_message(%{
        "job_id" => job.id,
        "message" => %{
          "client_message_id" => Ecto.UUID.generate(),
          "body" => secret
        }
      })

    assert rejected.status == 422

    assert rejected.resp_body ==
             "Submitted content was rejected because it appears to contain secret material."

    assert {:ok, inbox_message} =
             ControlPlane.create_message(%{
               job_id: job.id,
               sender: "worker:test",
               recipient: "operator",
               kind: :question,
               body: "Please review the contract.",
               payload: %{}
             })

    acknowledged =
      operator_conn(:post, "/control-plane/messages/#{inbox_message.id}/acknowledge")
      |> ControlPlaneDashboardController.acknowledge_operator_message(%{
        "message_id" => inbox_message.id,
        "operator" => "attacker"
      })

    assert acknowledged.status == 302
    assert %DateTime{} = Repo.get!(Message, inbox_message.id).read_at
  end

  test "real endpoint routes require Basic authentication and a same-session CSRF token" do
    job = fixture_job()

    authorization =
      Plug.BasicAuth.encode_basic_auth(
        "owner@example.test",
        "correct horse battery staple"
      )

    rejected =
      conn(:post, "/control-plane/jobs/#{job.id}/messages", "")
      |> Endpoint.call([])

    assert rejected.status == 401

    dashboard =
      conn(:get, "/control-plane")
      |> put_req_header("authorization", authorization)
      |> Endpoint.call([])

    assert dashboard.status == 200

    [csrf_token] =
      Regex.run(~r/name="_csrf_token" value="([^"]+)"/, dashboard.resp_body, capture: :all_but_first)

    client_message_id = Ecto.UUID.generate()

    body =
      URI.encode_query(%{
        "_csrf_token" => csrf_token,
        "message[client_message_id]" => client_message_id,
        "message[body]" => "Authenticated endpoint context"
      })

    posted =
      conn(:post, "/control-plane/jobs/#{job.id}/messages", body)
      |> put_req_header("authorization", authorization)
      |> put_req_header("content-type", "application/x-www-form-urlencoded")
      |> recycle_cookies(dashboard)
      |> Endpoint.call([])

    assert posted.status == 302

    assert %Message{sender: "owner@example.test"} =
             Repo.get_by!(Message, client_message_id: client_message_id)

    assert {:ok, inbox_message} =
             ControlPlane.create_message(%{
               job_id: job.id,
               sender: "worker:test",
               recipient: "operator",
               kind: :question,
               body: "Endpoint acknowledgment test",
               payload: %{}
             })

    acknowledged =
      conn(
        :post,
        "/control-plane/messages/#{inbox_message.id}/acknowledge",
        URI.encode_query(%{"_csrf_token" => csrf_token})
      )
      |> put_req_header("authorization", authorization)
      |> put_req_header("content-type", "application/x-www-form-urlencoded")
      |> recycle_cookies(dashboard)
      |> Endpoint.call([])

    assert acknowledged.status == 302
    assert %DateTime{} = Repo.get!(Message, inbox_message.id).read_at

    assert_raise Plug.CSRFProtection.InvalidCSRFTokenError, fn ->
      conn(:post, "/control-plane/messages/#{inbox_message.id}/acknowledge", "")
      |> put_req_header("authorization", authorization)
      |> put_req_header("content-type", "application/x-www-form-urlencoded")
      |> recycle_cookies(dashboard)
      |> Endpoint.call([])
    end
  end

  test "unauthenticated operator mutations never log body or Authorization values" do
    body_secret = "ghs_#{String.duplicate("u", 40)}"
    invalid_authorization = Plug.BasicAuth.encode_basic_auth("owner@example.test", "invalid-password")

    log =
      capture_log([level: :debug], fn ->
        rejected =
          conn(
            :post,
            "/control-plane/approvals/not-a-uuid/approved",
            URI.encode_query(%{"note" => body_secret})
          )
          |> put_req_header("authorization", invalid_authorization)
          |> put_req_header("content-type", "application/x-www-form-urlencoded")
          |> Endpoint.call([])

        assert rejected.status == 401
      end)

    refute log =~ body_secret
    refute log =~ invalid_authorization
  end

  test "authenticated operator validation failures never log body or Authorization values" do
    body_secret = "ghs_#{String.duplicate("a", 40)}"
    _job = fixture_job()

    authorization =
      Plug.BasicAuth.encode_basic_auth(
        "owner@example.test",
        "correct horse battery staple"
      )

    dashboard =
      conn(:get, "/control-plane")
      |> put_req_header("authorization", authorization)
      |> Endpoint.call([])

    [csrf_token] =
      Regex.run(~r/name="_csrf_token" value="([^"]+)"/, dashboard.resp_body, capture: :all_but_first)

    log =
      capture_log([level: :debug], fn ->
        rejected =
          conn(
            :post,
            "/control-plane/approvals/not-a-uuid/approved",
            URI.encode_query(%{"_csrf_token" => csrf_token, "note" => body_secret})
          )
          |> put_req_header("authorization", authorization)
          |> put_req_header("content-type", "application/x-www-form-urlencoded")
          |> recycle_cookies(dashboard)
          |> Endpoint.call([])

        assert rejected.status == 400
      end)

    refute log =~ body_secret
    refute log =~ authorization
  end

  test "operator endpoint rejects and never logs either accepted Slack webhook credential" do
    job = fixture_job()

    authorization =
      Plug.BasicAuth.encode_basic_auth(
        "owner@example.test",
        "correct horse battery staple"
      )

    dashboard =
      conn(:get, "/control-plane")
      |> put_req_header("authorization", authorization)
      |> Endpoint.call([])

    [csrf_token] =
      Regex.run(~r/name="_csrf_token" value="([^"]+)"/, dashboard.resp_body, capture: :all_but_first)

    for host <- ["hooks.slack.com", "hooks.slack-gov.com"] do
      webhook = "https://#{host}/services/T/B/secret"

      client_message_id = Ecto.UUID.generate()

      body =
        URI.encode_query(%{
          "_csrf_token" => csrf_token,
          "message[client_message_id]" => client_message_id,
          "message[body]" => "Accidental Slack webhook: #{webhook}"
        })

      log =
        capture_log([level: :debug], fn ->
          rejected =
            conn(:post, "/control-plane/jobs/#{job.id}/messages", body)
            |> put_req_header("authorization", authorization)
            |> put_req_header("content-type", "application/x-www-form-urlencoded")
            |> recycle_cookies(dashboard)
            |> Endpoint.call([])

          assert rejected.status == 422
        end)

      refute log =~ webhook
      refute Repo.get_by(Message, client_message_id: client_message_id)
    end
  end

  defp fixture_job do
    suffix = System.unique_integer([:positive])

    {:ok, project} =
      ControlPlane.create_project(%{
        name: "Operator messages #{suffix}",
        slug: "operator-messages-#{suffix}"
      })

    {:ok, repository} =
      ControlPlane.create_repository(%{
        project_id: project.id,
        provider: :github,
        full_name: "owner/operator-messages-#{suffix}",
        github_repository_id: suffix,
        clone_url: "https://github.com/owner/operator-messages-#{suffix}.git"
      })

    {:ok, work_item} =
      ControlPlane.create_work_item(%{
        project_id: project.id,
        tracker_kind: :linear,
        external_id: "operator-message-#{suffix}",
        identifier: "MSG-#{suffix}",
        title: "Durable operator context",
        state: "Todo"
      })

    {:ok, job} =
      ControlPlane.enqueue_job(%{
        work_item_id: work_item.id,
        repository_id: repository.id,
        kind: :agent,
        payload: %{"branch" => "codex/msg-#{suffix}"}
      })

    job
  end

  defp operator_conn(method, path) do
    method
    |> conn(path)
    |> init_test_session(%{})
    |> Phoenix.Controller.fetch_flash([])
    |> assign(:operator_authenticated, true)
    |> assign(:operator_name, "owner@example.test")
  end
end
