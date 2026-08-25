defmodule SymphonyElixir.ManualDashboardTest do
  use ExUnit.Case, async: false

  import Plug.Conn
  import Plug.Test

  alias Phoenix.HTML.Safe
  alias SymphonyElixir.ControlPlane.Job
  alias SymphonyElixir.ControlPlane.ManualReservation
  alias SymphonyElixir.ControlPlane.Message
  alias SymphonyElixir.ControlPlane.Repository
  alias SymphonyElixir.ControlPlane.WorkItem
  alias SymphonyElixirWeb.ControlPlaneDashboardController
  alias SymphonyElixirWeb.ControlPlaneDashboardHTML

  defmodule ManualService do
    def reserve_job(job_id, operator, opts) do
      respond(:reserve_job, [job_id, operator, opts])
    end

    def submit_handoff(reservation_id, operator, handoff, github_client, opts) do
      respond(:submit_handoff, [reservation_id, operator, handoff, github_client, opts])
    end

    def adopt_expired_handoff(reservation_id, operator, handoff, github_client, opts) do
      respond(:adopt_expired_handoff, [reservation_id, operator, handoff, github_client, opts])
    end

    def release_reservation(reservation_id, operator, github_client, opts) do
      respond(:release_reservation, [reservation_id, operator, github_client, opts])
    end

    def cancel_reservation(reservation_id, operator, github_client, opts) do
      respond(:cancel_reservation, [reservation_id, operator, github_client, opts])
    end

    defp respond(operation, arguments) do
      send(self(), {:manual_service_call, operation, arguments})
      Process.get({:manual_service_result, operation}, {:ok, %{}})
    end
  end

  setup do
    original_service = Application.get_env(:symphony_elixir, :manual_coordination_service)
    original_factory = Application.get_env(:symphony_elixir, :manual_github_client_factory)
    test_pid = self()

    Application.put_env(:symphony_elixir, :manual_coordination_service, ManualService)

    Application.put_env(:symphony_elixir, :manual_github_client_factory, fn ->
      send(test_pid, :github_client_constructed)
      {:ok, :server_owned_github_client}
    end)

    on_exit(fn ->
      restore_env(:manual_coordination_service, original_service)
      restore_env(:manual_github_client_factory, original_factory)
    end)

    :ok
  end

  test "reserve derives the operator from authentication and accepts only the job UUID" do
    job_id = Ecto.UUID.generate()

    conn =
      operator_conn(:post, "/control-plane/manual/jobs/#{job_id}/reserve")
      |> ControlPlaneDashboardController.reserve_manual_job(%{
        "job_id" => job_id,
        "operator" => "attacker",
        "repository" => "attacker/other",
        "branch" => "main"
      })

    assert conn.status == 302
    assert get_resp_header(conn, "location") == ["/control-plane"]
    assert_receive {:manual_service_call, :reserve_job, [^job_id, "owner@example.test", []]}
    refute_received :github_client_constructed
  end

  test "submit and expired adoption normalize only bounded handoff fields and use a server-owned GitHub client" do
    reservation_id = Ecto.UUID.generate()

    params = %{
      "reservation_id" => reservation_id,
      "repository" => "attacker/other",
      "branch" => "attacker-branch",
      "handoff" => %{
        "summary" => "Implemented the iOS route view.",
        "tests" => "mix test\nXcode simulator smoke test\n",
        "decisions" => "Kept the API contract unchanged",
        "blockers" => "",
        "artifacts" => "simulator build :: DerivedData/RoutePlanner.app",
        "commit" => String.duplicate("B", 40),
        "pull_request_number" => "42"
      }
    }

    submit_conn =
      operator_conn(:post, "/control-plane/manual/reservations/#{reservation_id}/handoff")
      |> ControlPlaneDashboardController.submit_manual_handoff(params)

    assert submit_conn.status == 302
    assert_receive :github_client_constructed

    assert_receive {:manual_service_call, :submit_handoff,
                    [
                      ^reservation_id,
                      "owner@example.test",
                      handoff,
                      :server_owned_github_client,
                      []
                    ]}

    assert handoff == %{
             "artifacts" => [
               %{
                 "label" => "simulator build",
                 "reference" => "DerivedData/RoutePlanner.app"
               }
             ],
             "blockers" => [],
             "commit" => String.duplicate("B", 40),
             "decisions" => ["Kept the API contract unchanged"],
             "pullRequestNumber" => 42,
             "summary" => "Implemented the iOS route view.",
             "tests" => ["mix test", "Xcode simulator smoke test"]
           }

    refute Map.has_key?(handoff, "repository")
    refute Map.has_key?(handoff, "branch")

    adopt_conn =
      operator_conn(:post, "/control-plane/manual/reservations/#{reservation_id}/adopt")
      |> ControlPlaneDashboardController.adopt_manual_handoff(params)

    assert adopt_conn.status == 302
    assert_receive :github_client_constructed

    assert_receive {:manual_service_call, :adopt_expired_handoff,
                    [
                      ^reservation_id,
                      "owner@example.test",
                      ^handoff,
                      :server_owned_github_client,
                      []
                    ]}
  end

  test "invalid identifiers and secret-bearing handoffs are rejected before dependencies are invoked" do
    invalid_conn =
      operator_conn(:post, "/control-plane/manual/jobs/not-a-uuid/reserve")
      |> ControlPlaneDashboardController.reserve_manual_job(%{"job_id" => "not-a-uuid"})

    assert invalid_conn.status == 400
    assert invalid_conn.resp_body == "Invalid manual workflow identifier."
    refute_received {:manual_service_call, _operation, _arguments}

    reservation_id = Ecto.UUID.generate()

    secret_conn =
      operator_conn(:post, "/control-plane/manual/reservations/#{reservation_id}/handoff")
      |> ControlPlaneDashboardController.submit_manual_handoff(%{
        "reservation_id" => reservation_id,
        "handoff" => %{
          "summary" => "Authorization: Bearer #{String.duplicate("a", 40)}",
          "commit" => String.duplicate("b", 40)
        }
      })

    assert secret_conn.status == 422

    assert secret_conn.resp_body ==
             "Submitted content was rejected because it appears to contain secret material."

    refute_received :github_client_constructed
    refute_received {:manual_service_call, _operation, _arguments}

    oversized_conn =
      operator_conn(:post, "/control-plane/manual/reservations/#{reservation_id}/handoff")
      |> ControlPlaneDashboardController.submit_manual_handoff(%{
        "reservation_id" => reservation_id,
        "handoff" => %{
          "summary" => String.duplicate(" ", 4_001) <> "bounded content",
          "commit" => String.duplicate("b", 40)
        }
      })

    assert oversized_conn.status == 422
    assert oversized_conn.resp_body == "Handoff fields are invalid or exceed the allowed limits."
    refute_received :github_client_constructed
    refute_received {:manual_service_call, _operation, _arguments}
  end

  test "release and cancel require stopped-session confirmation and preserve the authenticated operator" do
    reservation_id = Ecto.UUID.generate()

    unconfirmed =
      operator_conn(:post, "/control-plane/manual/reservations/#{reservation_id}/release")
      |> ControlPlaneDashboardController.release_manual_reservation(%{
        "reservation_id" => reservation_id
      })

    assert unconfirmed.status == 422
    assert unconfirmed.resp_body == "Confirm that the manual Codex session has stopped."
    refute_received :github_client_constructed

    release_conn =
      operator_conn(:post, "/control-plane/manual/reservations/#{reservation_id}/release")
      |> ControlPlaneDashboardController.release_manual_reservation(%{
        "reservation_id" => reservation_id,
        "confirm_session_stopped" => "yes",
        "operator" => "attacker"
      })

    assert release_conn.status == 302
    assert_receive :github_client_constructed

    assert_receive {:manual_service_call, :release_reservation, [^reservation_id, "owner@example.test", :server_owned_github_client, []]}

    cancel_conn =
      operator_conn(:post, "/control-plane/manual/reservations/#{reservation_id}/cancel")
      |> ControlPlaneDashboardController.cancel_manual_reservation(%{
        "reservation_id" => reservation_id,
        "confirm_session_stopped" => "yes"
      })

    assert cancel_conn.status == 302
    assert_receive :github_client_constructed

    assert_receive {:manual_service_call, :cancel_reservation, [^reservation_id, "owner@example.test", :server_owned_github_client, []]}
  end

  test "manual service failures render only fixed safe errors" do
    job_id = Ecto.UUID.generate()
    Process.put({:manual_service_result, :reserve_job}, {:error, {:database_error, "do not expose"}})

    conn =
      operator_conn(:post, "/control-plane/manual/jobs/#{job_id}/reserve")
      |> ControlPlaneDashboardController.reserve_manual_job(%{"job_id" => job_id})

    assert conn.status == 503
    assert conn.resp_body == "The control plane could not safely complete this action."
    refute conn.resp_body =~ "database_error"
    refute conn.resp_body =~ "do not expose"
  end

  test "missing GitHub configuration is reduced to one fixed fail-closed error" do
    reservation_id = Ecto.UUID.generate()

    Application.put_env(:symphony_elixir, :manual_github_client_factory, fn ->
      {:error, {:missing_private_key, "do not expose"}}
    end)

    conn =
      operator_conn(:post, "/control-plane/manual/reservations/#{reservation_id}/release")
      |> ControlPlaneDashboardController.release_manual_reservation(%{
        "reservation_id" => reservation_id,
        "confirm_session_stopped" => "yes"
      })

    assert conn.status == 503
    assert conn.resp_body == "GitHub verification is unavailable; the reservation was retained."
    refute conn.resp_body =~ "missing_private_key"
    refute conn.resp_body =~ "do not expose"
    refute_received {:manual_service_call, _operation, _arguments}
  end

  test "dashboard renders reservation actions and bounded handoff history without routing controls" do
    now = ~U[2026-08-24 20:00:00.000000Z]
    base_sha = String.duplicate("a", 40)
    commit_sha = String.duplicate("b", 40)
    repository = %Repository{full_name: "example/route-planner"}
    work_item = %WorkItem{identifier: "RP-21", title: "iOS route view"}

    candidate = %Job{
      id: Ecto.UUID.generate(),
      kind: :agent,
      status: :queued,
      attempt_count: 0,
      max_attempts: 3,
      payload: %{"branch" => "codex/rp-21", "baseSha" => base_sha},
      repository: repository,
      work_item: work_item,
      assigned_worker: nil
    }

    active =
      reservation_fixture(candidate, %{
        status: :active,
        expires_at: DateTime.add(now, 3_600, :second)
      })

    expired =
      reservation_fixture(candidate, %{
        status: :expired,
        expires_at: DateTime.add(now, -1, :second),
        last_error_code: "reservation_expired"
      })

    release_verifying =
      reservation_fixture(candidate, %{
        status: :release_verifying,
        release_action: :release,
        expires_at: DateTime.add(now, 3_600, :second)
      })

    completed =
      reservation_fixture(candidate, %{
        status: :completed,
        expires_at: DateTime.add(now, -1, :second),
        submitted_commit_sha: commit_sha,
        pull_request_number: 42,
        pull_request_url: "https://github.com/example/route-planner/pull/42",
        completed_at: now,
        message: %Message{id: Ecto.UUID.generate()},
        handoff: %{
          "summary" => "Built the native route view.",
          "tests" => ["Xcode simulator smoke test"],
          "decisions" => ["Kept shared API types"],
          "blockers" => [],
          "artifacts" => [%{"label" => "simulator build", "reference" => "DerivedData/RoutePlanner.app"}],
          "commit" => commit_sha,
          "pullRequestNumber" => 42
        }
      })

    snapshot = %{
      counts: %{
        queued: 1,
        reserved: 2,
        running: 0,
        pending_approvals: 0,
        online_workers: 0,
        failed: 0,
        failing_pull_requests: 0,
        failed_outbox: 0
      },
      approvals: [],
      workers: [],
      pull_requests: [],
      jobs: [candidate],
      reservable_jobs: [candidate],
      active_reservations: [active, expired, release_verifying],
      reservation_history: [completed],
      handoff_packages: %{
        active.id =>
          {:ok,
           %{
             data: %{},
             pretty_json: ~s({"task":{"prompt":"Build the actual iOS route view"}})
           }},
        expired.id => {:error, :handoff_package_too_large},
        release_verifying.id => {:error, :invalid_handoff_package}
      },
      generated_at: now
    }

    html =
      %{result: {:ok, snapshot}, csrf_token: "csrf"}
      |> ControlPlaneDashboardHTML.index()
      |> Safe.to_iodata()
      |> IO.iodata_to_binary()

    assert html =~ "/control-plane/manual/jobs/#{candidate.id}/reserve"
    assert html =~ "/control-plane/manual/reservations/#{active.id}/handoff"
    assert html =~ "/control-plane/manual/reservations/#{expired.id}/adopt"
    assert html =~ "/control-plane/manual/reservations/#{active.id}/release"
    assert html =~ "/control-plane/manual/reservations/#{active.id}/cancel"
    assert html =~ "/control-plane/manual/reservations/#{release_verifying.id}/release"
    refute html =~ "/control-plane/manual/reservations/#{release_verifying.id}/cancel"
    assert html =~ "Resume release verification"
    assert html =~ "prior safe-finish verification was interrupted"
    assert html =~ ~s(name="confirm_session_stopped")
    assert html =~ "codex/rp-21"
    assert html =~ base_sha
    assert html =~ commit_sha
    assert html =~ "Built the native route view."
    assert html =~ "Build the actual iOS route view"
    assert html =~ "stored task context exceeds the safe display limit"
    assert html =~ "Xcode simulator smoke test"
    assert html =~ "DerivedData/RoutePlanner.app"
    assert html =~ "https://github.com/example/route-planner/pull/42"
    refute html =~ ~s(name="repository")
    refute html =~ ~s(name="branch")
    refute html =~ "/merge"
    refute html =~ "/deploy"
    refute html =~ ~s(http-equiv="refresh")
  end

  defp operator_conn(method, path) do
    method
    |> conn(path)
    |> init_test_session(%{})
    |> Phoenix.Controller.fetch_flash([])
    |> assign(:operator_authenticated, true)
    |> assign(:operator_name, "owner@example.test")
  end

  defp reservation_fixture(job, overrides) do
    struct!(
      ManualReservation,
      Map.merge(
        %{
          id: Ecto.UUID.generate(),
          attempt_number: 1,
          operator: "owner@example.test",
          status: :active,
          repository_full_name: job.repository.full_name,
          base_branch: "main",
          base_sha: job.payload["baseSha"],
          branch: job.payload["branch"],
          expires_at: DateTime.utc_now(),
          handoff: %{},
          job: job,
          message: nil
        },
        overrides
      )
    )
  end

  defp restore_env(key, nil), do: Application.delete_env(:symphony_elixir, key)
  defp restore_env(key, value), do: Application.put_env(:symphony_elixir, key, value)
end
