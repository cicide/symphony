defmodule SymphonyElixir.ControlPlane.SchemaTest do
  use SymphonyElixir.DataCase, async: true

  alias SymphonyElixir.ControlPlane
  alias SymphonyElixir.ControlPlane.Job
  alias SymphonyElixir.ControlPlane.ManualHandoff
  alias SymphonyElixir.ControlPlane.Message
  alias SymphonyElixir.ControlPlane.OutboxEvent
  alias SymphonyElixir.ControlPlane.RunEvent
  alias SymphonyElixir.ControlPlane.SecretGuard
  alias SymphonyElixir.ControlPlane.Worker
  alias SymphonyElixir.ControlPlane.WorkerCredential
  alias SymphonyElixir.ControlPlane.WorkItem

  test "persists UUID and microsecond PostgreSQL records without plaintext worker credentials" do
    credential = String.duplicate("worker-secret-", 4)
    %{worker: worker} = fixture_graph(credential: credential)

    persisted_worker = Repo.get!(Worker, worker.id)

    assert {:ok, ^persisted_worker} = ControlPlane.authenticate_worker(credential)
    assert persisted_worker.credential == nil
    refute persisted_worker.credential_digest == credential
    assert String.length(persisted_worker.credential_digest) == 64
    assert {:ok, _uuid} = Ecto.UUID.cast(persisted_worker.id)
    assert persisted_worker.inserted_at.microsecond |> elem(1) == 6
  end

  test "rejects secrets from JSONB and credentials embedded in repository URLs" do
    %{project: project, repository: repository, work_item: work_item} = fixture_graph()

    assert {:error, changeset} =
             ControlPlane.enqueue_job(%{
               work_item_id: work_item.id,
               repository_id: repository.id,
               kind: :agent,
               payload: %{"nested" => %{"api_key" => "plaintext"}}
             })

    assert "must not contain secret material at nested.api_key" in errors_on(changeset).payload

    assert {:error, repository_changeset} =
             ControlPlane.create_repository(%{
               project_id: project.id,
               provider: :github,
               full_name: "owner/second",
               github_repository_id: System.unique_integer([:positive]),
               clone_url: "https://user:password@github.com/owner/second.git"
             })

    assert "must not embed credentials" in errors_on(repository_changeset).clone_url

    test_token = "sk-#{String.duplicate("s", 32)}"

    assert {:error, work_item_changeset} =
             ControlPlane.create_work_item(%{
               project_id: project.id,
               tracker_kind: :linear,
               external_id: "secret-bearing-linear-item",
               identifier: "RP-SECRET",
               title: "Accidental credential",
               description: "Copied value #{test_token}",
               state: "Todo",
               tracker_snapshot: %{}
             })

    assert "must not contain secret material" in errors_on(work_item_changeset).description
    refute inspect(work_item_changeset.errors) =~ test_token
  end

  test "rejects an exact generated worker bearer from every coordination persistence boundary" do
    %{project: project} = fixture_graph()
    bearer = WorkerCredential.generate()
    assert bearer =~ ~r/\Asymw_v1_[A-Za-z0-9_-]{64}\z/

    assert {:error, message_changeset} =
             %Message{}
             |> Message.changeset(%{
               job_id: Ecto.UUID.generate(),
               sender: "operator",
               recipient: "next-agent",
               kind: :coordination,
               body: "Accidental worker bearer: #{bearer}",
               payload: %{}
             })
             |> Repo.insert()

    assert "must not contain secret material" in errors_on(message_changeset).body

    assert {:error, :secret_material} =
             ManualHandoff.validate(%{
               "summary" => "Accidental worker bearer: #{bearer}",
               "tests" => [],
               "decisions" => [],
               "blockers" => [],
               "artifacts" => [],
               "commit" => String.duplicate("a", 40)
             })

    assert {:error, work_item_changeset} =
             ControlPlane.create_work_item(%{
               project_id: project.id,
               tracker_kind: :linear,
               external_id: "worker-bearer-linear-item",
               identifier: "RP-WORKER-BEARER",
               title: "Bearer rejection",
               description: "Accidental worker bearer: #{bearer}",
               state: "Todo",
               tracker_snapshot: %{"copied_value" => bearer}
             })

    assert "must not contain secret material" in errors_on(work_item_changeset).description

    assert "must not contain secret material at copied_value" in errors_on(work_item_changeset).tracker_snapshot

    assert {:error, run_event_changeset} =
             %RunEvent{}
             |> RunEvent.changeset(%{
               run_id: Ecto.UUID.generate(),
               job_id: Ecto.UUID.generate(),
               worker_id: Ecto.UUID.generate(),
               sequence: 1,
               source: "worker",
               source_sequence: 1,
               kind: "worker.output",
               payload: %{"copied_value" => bearer},
               occurred_at: DateTime.utc_now()
             })
             |> Repo.insert()

    assert "must not contain secret material at copied_value" in errors_on(run_event_changeset).payload

    assert {:error, outbox_changeset} =
             %OutboxEvent{}
             |> OutboxEvent.changeset(%{
               aggregate_type: "job",
               aggregate_id: Ecto.UUID.generate(),
               topic: "test",
               event_type: "test.created",
               idempotency_key: "worker-bearer:#{Ecto.UUID.generate()}",
               payload: %{"copied_value" => bearer}
             })
             |> Repo.insert()

    assert "must not contain secret material at copied_value" in errors_on(outbox_changeset).payload

    for changeset <- [
          message_changeset,
          work_item_changeset,
          run_event_changeset,
          outbox_changeset
        ] do
      refute inspect(changeset.errors) =~ bearer
    end
  end

  test "recognizes and rejects both accepted Slack webhook credential hosts" do
    for host <- ["hooks.slack.com", "hooks.slack-gov.com"] do
      webhook = "https://#{host}/services/T/B/secret"

      assert SecretGuard.secret_material_path(%{"copied_value" => webhook}) == ["copied_value"]

      changeset =
        Message.changeset(%Message{}, %{
          job_id: Ecto.UUID.generate(),
          sender: "operator",
          recipient: "next-agent",
          kind: :coordination,
          body: "Accidental Slack webhook: #{webhook}",
          payload: %{}
        })

      refute changeset.valid?
      assert "must not contain secret material" in errors_on(changeset).body
      refute inspect(changeset.errors) =~ webhook
    end
  end

  test "stores list-shaped labels, blockers, and capabilities and JSONB payloads" do
    %{worker: worker, work_item: work_item, repository: repository} =
      fixture_graph(
        worker_capabilities: ["XCODE", "IOS", "ios"],
        labels: ["mobile", "pilot"],
        blocked_by: ["RP-1"]
      )

    {:ok, job} =
      ControlPlane.enqueue_job(%{
        work_item_id: work_item.id,
        repository_id: repository.id,
        kind: :agent,
        required_capabilities: ["IOS", "ios"],
        payload: %{"target" => "iphone"}
      })

    assert worker.capabilities == ["ios", "xcode"]
    assert work_item.labels == ["mobile", "pilot"]
    assert work_item.blocked_by == ["RP-1"]
    assert job.required_capabilities == ["ios"]
    assert job.payload == %{"target" => "iphone"}
  end

  test "rejects capability spellings that workers cannot advertise" do
    %{repository: repository, work_item: work_item} = fixture_graph()

    assert {:error, changeset} =
             ControlPlane.enqueue_job(%{
               work_item_id: work_item.id,
               repository_id: repository.id,
               kind: :agent,
               required_capabilities: ["ios:xcode"]
             })

    assert "must contain valid capability names" in errors_on(changeset).required_capabilities

    worker_changeset =
      Worker.changeset(%Worker{}, %{
        name: "invalid-capability-worker",
        host: "invalid-capability-worker.test",
        platform: "macos",
        capabilities: ["xcode/16"],
        credential: String.duplicate("worker-capability-secret-", 2)
      })

    assert "must contain valid capability names" in errors_on(worker_changeset).capabilities
  end

  test "work item changesets enforce the provider title and canonical URL byte limits" do
    attrs = %{
      project_id: Ecto.UUID.generate(),
      tracker_kind: :linear,
      external_id: "linear-boundary",
      identifier: "RP-BOUNDARY",
      title: String.duplicate("t", 1_000),
      state: "Todo",
      url: canonical_linear_url(2_048),
      labels: [],
      blocked_by: [],
      tracker_snapshot: %{},
      orchestration_status: :pending
    }

    assert WorkItem.changeset(%WorkItem{}, attrs).valid?

    title_changeset = WorkItem.changeset(%WorkItem{}, %{attrs | title: attrs.title <> "t"})
    refute title_changeset.valid?
    assert "should be at most 1000 byte(s)" in errors_on(title_changeset).title

    url_changeset = WorkItem.changeset(%WorkItem{}, %{attrs | url: attrs.url <> "u"})
    refute url_changeset.valid?
    assert "should be at most 2048 byte(s)" in errors_on(url_changeset).url
  end

  test "enforces unique outbox idempotency keys" do
    id = Ecto.UUID.generate()

    attrs = %{
      aggregate_type: "job",
      aggregate_id: id,
      topic: "test",
      event_type: "test.created",
      idempotency_key: "test:#{id}",
      payload: %{}
    }

    {:ok, _event} = Repo.insert(OutboxEvent.changeset(%OutboxEvent{}, attrs))
    {:error, changeset} = Repo.insert(OutboxEvent.changeset(%OutboxEvent{}, attrs))

    assert "has already been taken" in errors_on(changeset).idempotency_key
  end

  test "protected job changesets derive typed approval actions and stable input digests" do
    %{repository: repository, work_item: work_item, worker: worker} = fixture_graph()

    {:ok, job} =
      ControlPlane.enqueue_job(%{
        work_item_id: work_item.id,
        repository_id: repository.id,
        assigned_worker_id: worker.id,
        kind: :deploy,
        payload: %{"environment" => "production"}
      })

    assert job.approval_action == :deploy
    assert String.length(job.approval_input_digest) == 64

    changeset = Job.changeset(job, %{approval_action: :merge})
    assert "must be deploy for this job kind" in errors_on(changeset).approval_action

    ordinary_with_approval =
      Job.changeset(%Job{}, %{
        work_item_id: work_item.id,
        repository_id: repository.id,
        kind: :agent,
        approval_action: :merge,
        payload: %{}
      })

    assert "must be empty for this job kind" in errors_on(ordinary_with_approval).approval_action

    unpinned =
      Job.changeset(%Job{}, %{
        work_item_id: work_item.id,
        repository_id: repository.id,
        kind: :deploy,
        payload: %{"environment" => "production"}
      })

    assert "must be pinned before a protected job is enqueued" in errors_on(unpinned).assigned_worker_id
  end

  defp fixture_graph(opts \\ []) do
    suffix = System.unique_integer([:positive])
    credential = Keyword.get(opts, :credential, String.duplicate("fixture-worker-token-", 3))

    {:ok, project} =
      ControlPlane.create_project(%{
        name: "Route Planner #{suffix}",
        slug: "route-planner-#{suffix}"
      })

    {:ok, repository} =
      ControlPlane.create_repository(%{
        project_id: project.id,
        provider: :github,
        full_name: "owner/route-planner-#{suffix}",
        github_repository_id: suffix,
        clone_url: "https://github.com/owner/route-planner-#{suffix}.git"
      })

    {:ok, work_item} =
      ControlPlane.create_work_item(%{
        project_id: project.id,
        tracker_kind: :linear,
        external_id: "external-#{suffix}",
        identifier: "RP-#{suffix}",
        title: "Pilot task",
        state: "Todo",
        labels: Keyword.get(opts, :labels, []),
        blocked_by: Keyword.get(opts, :blocked_by, [])
      })

    {:ok, worker} =
      ControlPlane.register_worker(%{
        name: "worker-#{suffix}",
        host: "macbook-#{suffix}",
        platform: "macos",
        status: :online,
        draining: false,
        registered_credential_generation: 1,
        capabilities: Keyword.get(opts, :worker_capabilities, []),
        repository_ids: [repository.id],
        credential: credential
      })

    %{project: project, repository: repository, work_item: work_item, worker: worker}
  end

  defp canonical_linear_url(byte_length) do
    prefix = "https://linear.app/"
    prefix <> String.duplicate("u", byte_length - byte_size(prefix))
  end

  defp errors_on(changeset) do
    Ecto.Changeset.traverse_errors(changeset, fn {message, opts} ->
      Regex.replace(~r"%{(\w+)}", message, fn _, key ->
        opts |> Keyword.get(String.to_existing_atom(key), key) |> to_string()
      end)
    end)
  end
end
