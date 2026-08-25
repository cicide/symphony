defmodule SymphonyElixir.ControlPlaneDashboardProjectionTest do
  use ExUnit.Case, async: true

  alias Phoenix.HTML.Safe
  alias SymphonyElixir.ControlPlane.ApprovalRequest
  alias SymphonyElixir.ControlPlane.Job
  alias SymphonyElixir.ControlPlane.Message
  alias SymphonyElixir.ControlPlane.PullRequestProjection
  alias SymphonyElixir.ControlPlane.Repository
  alias SymphonyElixir.ControlPlane.Worker
  alias SymphonyElixir.ControlPlane.WorkerRepositoryScope
  alias SymphonyElixir.ControlPlane.WorkItem
  alias SymphonyElixirWeb.ControlPlaneDashboardController
  alias SymphonyElixirWeb.ControlPlaneDashboardHTML

  test "renders bounded job errors and read-only PR check and review state" do
    now = ~U[2026-08-24 20:00:00.000000Z]
    long_error = "repository_credential_configuration_error:" <> String.duplicate("x", 500)

    work_item = %WorkItem{identifier: "RP-7", title: "Pilot task"}
    repository = %Repository{full_name: "example/route-planner"}

    job = %Job{
      id: Ecto.UUID.generate(),
      kind: :agent,
      status: :failed,
      attempt_count: 2,
      max_attempts: 3,
      last_error: long_error,
      work_item: work_item,
      repository: repository,
      assigned_worker: nil
    }

    pull_request = %PullRequestProjection{
      number: 7,
      url: "https://github.com/example/route-planner/pull/7",
      head_branch: "codex/rp-7",
      head_sha: String.duplicate("a", 40),
      base_branch: "main",
      draft: false,
      state: :merged,
      check_state: :success,
      review_state: :approved,
      last_reconciled_at: now,
      last_reconcile_error: "github_status_error",
      job: job,
      repository: repository
    }

    snapshot = %{
      counts: %{
        queued: 0,
        running: 0,
        pending_approvals: 0,
        online_workers: 0,
        failed: 1,
        failing_pull_requests: 0,
        failed_outbox: 0
      },
      approvals: [],
      workers: [],
      pull_requests: [pull_request],
      jobs: [job],
      reservable_jobs: [],
      active_reservations: [],
      reservation_history: [],
      handoff_packages: %{},
      generated_at: now
    }

    html =
      %{result: {:ok, snapshot}, csrf_token: "csrf"}
      |> ControlPlaneDashboardHTML.index()
      |> Safe.to_iodata()
      |> IO.iodata_to_binary()

    assert html =~ "repository_credential_configuration_error:"
    refute html =~ String.duplicate("x", 241)
    assert html =~ "github_status_error"
    assert html =~ "success"
    assert html =~ "approved"
    assert html =~ "merged"
    assert html =~ ~r/state-badge state-badge-warning[^>]*>merged/
    refute html =~ ">Merge<"
    refute html =~ "/merge"
  end

  test "prominently renders jobs requiring reconciliation" do
    now = ~U[2026-08-24 20:00:00.000000Z]
    repository = %Repository{full_name: "example/route-planner"}
    work_item = %WorkItem{identifier: "RP-RECON", title: "Inspect ambiguous work"}

    job = %Job{
      id: Ecto.UUID.generate(),
      kind: :agent,
      status: :reconciliation_required,
      payload: %{"branch" => "codex/rp-recon"},
      last_error: "lease_expired_reconciliation_required",
      updated_at: now,
      work_item: work_item,
      repository: repository,
      assigned_worker: nil
    }

    snapshot = %{
      counts: %{
        queued: 0,
        reserved: 0,
        running: 0,
        reconciliation_required: 2,
        pending_approvals: 0,
        online_workers: 0,
        unread_messages: 0,
        failed: 0,
        failing_pull_requests: 0,
        failed_outbox: 0
      },
      approvals: [],
      workers: [],
      operator_messages: [],
      pull_requests: [],
      jobs: [],
      reconciliation_jobs: [job],
      reservable_jobs: [],
      active_reservations: [],
      reservation_history: [],
      handoff_packages: %{},
      generated_at: now
    }

    html =
      %{result: {:ok, snapshot}, csrf_token: "csrf"}
      |> ControlPlaneDashboardHTML.index()
      |> Safe.to_iodata()
      |> IO.iodata_to_binary()

    assert html =~ "Reconcile now"
    assert html =~ "Reconciliation required"
    assert html =~ job.id
    assert html =~ "codex/rp-recon"
    assert html =~ "lease_expired_reconciliation_required"
    assert html =~ "Never return the original job to the queue."
    assert html =~ "mix symphony.job.reconciliation.list --limit 100"
    assert html =~ "repeated offset-zero listing contract"
  end

  test "approval rows expose the exact fixed target and require explicit confirmation" do
    now = ~U[2026-08-24 20:00:00.000000Z]
    digest = String.duplicate("d", 64)
    repository = %Repository{full_name: "example/route-planner"}
    work_item = %WorkItem{identifier: "RP-9", title: "Protected release"}

    job = %Job{
      id: Ecto.UUID.generate(),
      kind: :deploy,
      status: :queued,
      attempt_count: 0,
      max_attempts: 1,
      payload: %{
        "branch" => "codex/rp-9",
        "baseSha" => String.duplicate("a", 40),
        "environment" => "routeplanner-staging"
      },
      work_item: work_item,
      repository: repository,
      assigned_worker: nil
    }

    approval = %ApprovalRequest{
      id: Ecto.UUID.generate(),
      action: :deploy,
      input_digest: digest,
      reason: "Publish the reviewed staging artifact",
      job: job
    }

    snapshot = %{
      counts: %{
        queued: 1,
        running: 0,
        pending_approvals: 1,
        online_workers: 0,
        failed: 0,
        failing_pull_requests: 0,
        failed_outbox: 0
      },
      approvals: [approval],
      workers: [],
      pull_requests: [],
      jobs: [job],
      reservable_jobs: [],
      active_reservations: [],
      reservation_history: [],
      handoff_packages: %{},
      generated_at: now
    }

    html =
      %{result: {:ok, snapshot}, csrf_token: "csrf"}
      |> ControlPlaneDashboardHTML.index()
      |> Safe.to_iodata()
      |> IO.iodata_to_binary()

    assert html =~ "example/route-planner"
    assert html =~ "branch=codex/rp-9"
    assert html =~ "base=#{String.duplicate("a", 40)}"
    assert html =~ "target=routeplanner-staging"
    assert html =~ digest
    assert html =~ ~s(name="confirm_exact_input")
    assert html =~ "I verified this repository, target, and exact digest."

    conn =
      Plug.Test.conn(:post, "/control-plane/approvals/#{approval.id}/approved")
      |> ControlPlaneDashboardController.decide_approval(%{
        "approval_id" => approval.id,
        "decision" => "approved"
      })

    assert conn.status == 422
    assert conn.resp_body == "Exact approval input confirmation is required"

    malformed =
      Plug.Test.conn(:post, "/control-plane/approvals/not-a-uuid/approved")
      |> ControlPlaneDashboardController.decide_approval(%{
        "approval_id" => "not-a-uuid",
        "decision" => "approved",
        "confirm_exact_input" => "yes"
      })

    assert malformed.status == 400
    assert malformed.resp_body == "Invalid approval identifier."
  end

  test "renders a bounded escaped operator inbox and only safe worker claim controls" do
    now = ~U[2026-08-24 20:00:00.000000Z]
    repository = %Repository{full_name: "example/route-planner"}
    work_item = %WorkItem{identifier: "RP-12", title: "Coordinate native clients"}

    job = %Job{
      id: Ecto.UUID.generate(),
      kind: :agent,
      status: :running,
      work_item: work_item,
      repository: repository,
      assigned_worker: nil
    }

    message = %Message{
      id: Ecto.UUID.generate(),
      sender: "worker:test",
      recipient: "operator",
      kind: :question,
      body: "Check <script>alert(1)</script> " <> String.duplicate("x", 2_100) <> "END-MARKER",
      inserted_at: now,
      job: job
    }

    repository_scopes =
      Enum.map(1..10, fn index ->
        %WorkerRepositoryScope{
          repository: %Repository{full_name: "example/worker-scope-#{String.pad_leading("#{index}", 2, "0")}"}
        }
      end)

    active = %Worker{
      id: Ecto.UUID.generate(),
      name: "windows-routeplanner",
      platform: "win32",
      status: :online,
      capabilities: ["route-planner", "windows"],
      max_concurrency: 1,
      draining: false,
      credential_generation: 1,
      registered_credential_generation: 1,
      last_heartbeat_at: now,
      repository_scopes: repository_scopes
    }

    resumable = %Worker{
      active
      | id: Ecto.UUID.generate(),
        name: "mac-routeplanner",
        platform: "darwin",
        draining: true,
        credential_generation: 2,
        registered_credential_generation: 2,
        repository_scopes: []
    }

    awaiting_registration = %Worker{
      active
      | id: Ecto.UUID.generate(),
        name: "rotated-worker",
        draining: true,
        credential_generation: 3,
        registered_credential_generation: 2,
        repository_scopes: []
    }

    unloaded_scopes = %Worker{
      id: Ecto.UUID.generate(),
      name: "offline-worker",
      host: "offline-worker.test",
      platform: "linux",
      status: :offline,
      capabilities: [],
      max_concurrency: 1,
      draining: true,
      credential_generation: 1
    }

    snapshot = %{
      counts: %{
        queued: 0,
        reserved: 0,
        running: 1,
        pending_approvals: 0,
        online_workers: 3,
        unread_messages: 1,
        failed: 0,
        failing_pull_requests: 0,
        failed_outbox: 0
      },
      approvals: [],
      workers: [active, resumable, awaiting_registration, unloaded_scopes],
      operator_messages: [message],
      pull_requests: [],
      jobs: [job],
      reservable_jobs: [],
      active_reservations: [],
      reservation_history: [],
      handoff_packages: %{},
      generated_at: now
    }

    html =
      %{result: {:ok, snapshot}, csrf_token: "csrf"}
      |> ControlPlaneDashboardHTML.index()
      |> Safe.to_iodata()
      |> IO.iodata_to_binary()

    assert html =~ "Operator inbox"
    assert html =~ "worker:test"
    assert html =~ "&lt;script&gt;alert(1)&lt;/script&gt;"
    refute html =~ "<script>alert(1)</script>"
    refute html =~ "END-MARKER"
    assert html =~ "/control-plane/messages/#{message.id}/acknowledge"
    assert html =~ "/control-plane/jobs/#{job.id}/messages"
    assert html =~ ~s(name="message[body]")
    assert html =~ ~r/name="message\[client_message_id\]" value="[0-9a-f-]{36}"/
    assert html =~ "/control-plane/workers/#{active.id}/draining"
    assert html =~ ~s(value="drain")
    assert html =~ "/control-plane/workers/#{resumable.id}/draining"
    assert html =~ ~s(value="resume")
    refute html =~ "/control-plane/workers/#{awaiting_registration.id}/draining"
    assert html =~ "Awaiting current credential registration."
    assert html =~ ~s(name="confirm_worker_action")
    assert html =~ "Repository scopes"
    assert html =~ "example/worker-scope-01"
    assert html =~ "example/worker-scope-08"
    refute html =~ "example/worker-scope-09"
    assert html =~ "+2 more"
    assert html =~ "No repositories assigned"
    assert html =~ "Unavailable in this snapshot"
  end
end
