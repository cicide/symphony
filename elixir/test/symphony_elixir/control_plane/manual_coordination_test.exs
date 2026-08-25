defmodule SymphonyElixir.ControlPlane.ManualCoordinationTest do
  use SymphonyElixir.DataCase, async: false

  alias Ecto.Adapters.SQL
  alias SymphonyElixir.ControlPlane
  alias SymphonyElixir.ControlPlane.AuditEvent
  alias SymphonyElixir.ControlPlane.Job
  alias SymphonyElixir.ControlPlane.ManualCoordination
  alias SymphonyElixir.ControlPlane.ManualHandoff
  alias SymphonyElixir.ControlPlane.ManualReservation
  alias SymphonyElixir.ControlPlane.Message
  alias SymphonyElixir.ControlPlane.OutboxEvent
  alias SymphonyElixir.ControlPlane.PullRequestProjection
  alias SymphonyElixir.ControlPlane.Run
  alias SymphonyElixir.GitHubApp.Client.PullRequestSnapshot
  alias SymphonyElixirWeb.WorkerProtocol

  defmodule GitHubAdapter do
    @behaviour SymphonyElixir.ControlPlane.ManualGitHub

    @impl true
    def branch_head(client, reservation) do
      send(client.test_pid, {:manual_github_branch_head, reservation.id})

      case client.branch_head do
        branch_head when is_function(branch_head, 1) -> branch_head.(reservation)
        branch_head -> branch_head
      end
    end

    @impl true
    def reconcile_draft_pull_request(client, reservation, commit_sha) do
      send(client.test_pid, {:manual_github_reconcile, reservation.id, commit_sha})

      case client.reconcile do
        :success ->
          {:ok,
           %PullRequestSnapshot{
             repository_id: reservation.github_repository_id,
             repository_full_name: reservation.repository_full_name,
             number: 42,
             url: "https://github.com/#{reservation.repository_full_name}/pull/42",
             head_branch: reservation.branch,
             head_sha: commit_sha,
             base_branch: reservation.base_branch,
             draft: true,
             state: :open,
             check_state: :unknown,
             review_state: :unknown,
             check_run_count: 0,
             status_context_count: 0,
             review_count: 0,
             requested_review_count: 0
           }}

        result ->
          result
      end
    end
  end

  test "default reservation expiry is anchored to PostgreSQL transaction time" do
    graph = fixture_graph()
    before_reservation = database_clock!()

    assert {:ok, reservation} =
             ManualCoordination.reserve_job(graph.job.id, "database-clock-owner")

    after_reservation = database_clock!()
    lower_bound = DateTime.add(before_reservation, 14_400, :second)
    upper_bound = DateTime.add(after_reservation, 14_400, :second)

    assert between?(reservation.expires_at, lower_bound, upper_bound)
  end

  test "test clock override governs reserve, expiry, adoption, submit, and release transitions" do
    graph = fixture_graph()
    test_now = DateTime.add(database_clock!(), 86_400, :second)
    expires_at = DateTime.add(test_now, 60, :second)
    commit_sha = String.duplicate("b", 40)

    assert {:ok, reservation} =
             ManualCoordination.reserve_job(graph.job.id, "clock-owner",
               now: test_now,
               reservation_seconds: 60
             )

    assert reservation.expires_at == expires_at
    assert {:ok, expired_count} = ManualCoordination.expire_stale_reservations(expires_at)
    assert expired_count >= 1
    assert Repo.get!(ManualReservation, reservation.id).status == :expired

    client = %{
      test_pid: self(),
      branch_head: {:ok, {:present, commit_sha}},
      reconcile: :success
    }

    assert {:ok, completed} =
             ManualCoordination.adopt_expired_handoff(
               reservation.id,
               "clock-owner",
               handoff(commit_sha),
               client,
               now: expires_at,
               reservation_seconds: 60,
               github_adapter: GitHubAdapter
             )

    assert completed.reservation.completed_at == expires_at
    assert completed.job.completed_at == expires_at

    release_graph = fixture_graph()
    release_now = DateTime.add(test_now, 120, :second)

    assert {:ok, releasable} =
             ManualCoordination.reserve_job(release_graph.job.id, "release-clock-owner", now: test_now)

    release_client = %{
      test_pid: self(),
      branch_head: {:ok, {:present, release_graph.base_sha}},
      reconcile: :unused
    }

    assert {:ok, released} =
             ManualCoordination.release_reservation(
               releasable.id,
               "release-clock-owner",
               release_client,
               now: release_now,
               github_adapter: GitHubAdapter
             )

    assert released.reservation.released_at == release_now
  end

  test "manual success creates no native run and is exactly idempotent" do
    graph = fixture_graph()
    now = future_now()
    commit_sha = String.duplicate("b", 40)
    handoff = handoff(commit_sha, 42)

    assert {:ok, reservation} =
             ManualCoordination.reserve_job(graph.job.id, "owner@example.test", now: now)

    assert reservation.status == :active
    assert reservation.attempt_number == 1
    assert reservation.repository_full_name == graph.repository.full_name
    assert reservation.base_sha == graph.base_sha
    assert reservation.branch == graph.branch
    assert Repo.get!(Job, graph.job.id).status == :reserved
    assert Repo.aggregate(from(run in Run, where: run.job_id == ^graph.job.id), :count) == 0
    assert {:ok, owned} = ManualCoordination.get_reservation(reservation.id, "owner@example.test")
    assert owned.id == reservation.id

    assert {:error, :reservation_operator_mismatch} =
             ManualCoordination.get_reservation(reservation.id, "different-owner")

    client = %{test_pid: self(), branch_head: {:ok, {:present, commit_sha}}, reconcile: :success}
    reservation_id = reservation.id

    assert {:ok, result} =
             ManualCoordination.submit_handoff(
               reservation.id,
               "owner@example.test",
               handoff,
               client,
               now: now,
               github_adapter: GitHubAdapter
             )

    assert_receive {:manual_github_branch_head, ^reservation_id}
    assert_receive {:manual_github_reconcile, ^reservation_id, ^commit_sha}
    assert_receive {:manual_github_branch_head, ^reservation_id}
    assert result.reservation.status == :completed
    assert result.job.status == :succeeded
    assert result.message.kind == :status
    assert result.message.recipient == "next-agent"
    assert result.message.payload["handoff"] == handoff
    assert result.pull_request.number == 42
    assert result.pull_request.head_sha == commit_sha
    assert Repo.aggregate(from(run in Run, where: run.job_id == ^graph.job.id), :count) == 0

    assert %PullRequestProjection{number: 42, head_sha: ^commit_sha} =
             Repo.get_by!(PullRequestProjection, job_id: graph.job.id)

    assert Repo.aggregate(
             from(message in Message, where: message.job_id == ^graph.job.id),
             :count
           ) == 1

    {:ok, dependent} =
      ControlPlane.enqueue_job(%{
        work_item_id: graph.work_item.id,
        repository_id: graph.repository.id,
        kind: :agent,
        payload: %{
          "prompt" => "Consume the manual handoff",
          "workspaceKey" => "manual-dependent-#{System.unique_integer([:positive])}",
          "branch" => "codex/manual-dependent-#{System.unique_integer([:positive])}",
          "baseSha" => commit_sha
        }
      })

    {:ok, _dependency} =
      ControlPlane.add_dependency(%{job_id: dependent.id, depends_on_job_id: graph.job.id})

    {:ok, worker} =
      ControlPlane.register_worker(%{
        name: "manual-handoff-consumer-#{System.unique_integer([:positive])}",
        host: "manual-handoff-consumer.test",
        platform: "linux",
        status: :online,
        draining: false,
        registered_credential_generation: 1,
        capabilities: [],
        repository_ids: [graph.repository.id],
        credential: "manual-handoff-consumer-#{String.duplicate("w", 48)}"
      })

    {:ok, claim} =
      ControlPlane.claim_next_job(
        worker.id,
        worker.credential_generation,
        "manual-handoff-test",
        now: now
      )

    assert {:ok, %{messages: [visible], next_after_message_id: nil}} =
             ControlPlane.list_coordination_messages(
               claim.run.id,
               worker.id,
               worker.credential_generation,
               claim.lease_token,
               claim.fencing_token,
               now: now
             )

    assert visible.id == result.message.id
    assert {:ok, [projected]} = WorkerProtocol.coordination_messages([visible])
    assert projected.payload["handoff"]["tests"] == ["mix test"]

    assert projected.payload["handoff"]["decisions"] == [
             "Kept merge outside the manual workflow."
           ]

    assert projected.payload["handoff"]["blockers"] == []
    assert projected.payload["commit"] == commit_sha
    assert projected.payload["pull_request"]["number"] == 42

    assert Repo.aggregate(
             from(event in AuditEvent,
               where:
                 event.target_id == ^reservation.id and
                   event.action == "manual_reservation.completed"
             ),
             :count
           ) == 1

    assert Repo.aggregate(
             from(event in OutboxEvent,
               where:
                 event.aggregate_id == ^reservation.id and
                   event.event_type == "manual_handoff.completed"
             ),
             :count
           ) == 1

    assert {:ok, replayed} =
             ManualCoordination.submit_handoff(
               reservation.id,
               "owner@example.test",
               handoff,
               %{test_pid: self(), branch_head: {:error, :must_not_run}, reconcile: :must_not_run},
               now: now,
               github_adapter: GitHubAdapter
             )

    assert replayed.reservation.id == result.reservation.id
    assert replayed.message.id == result.message.id
    refute_receive {:manual_github_branch_head, _reservation_id}
    refute_receive {:manual_github_reconcile, _reservation_id, _sha}
  end

  test "expired submission stays reserved and performs no GitHub call" do
    graph = fixture_graph()
    now = future_now()

    assert {:ok, reservation} =
             ManualCoordination.reserve_job(graph.job.id, "owner", now: now, reservation_seconds: 60)

    assert {:error, :reservation_expired} =
             ManualCoordination.submit_handoff(
               reservation.id,
               "owner",
               handoff(String.duplicate("b", 40)),
               %{test_pid: self(), branch_head: {:error, :must_not_run}, reconcile: :must_not_run},
               now: DateTime.add(now, 60, :second),
               github_adapter: GitHubAdapter
             )

    assert Repo.get!(ManualReservation, reservation.id).status == :expired
    assert Repo.get!(Job, graph.job.id).status == :reserved
    refute_receive {:manual_github_branch_head, _reservation_id}

    commit_sha = String.duplicate("b", 40)

    assert {:ok, adopted} =
             ManualCoordination.adopt_expired_handoff(
               reservation.id,
               "owner",
               handoff(commit_sha),
               %{test_pid: self(), branch_head: {:ok, {:present, commit_sha}}, reconcile: :success},
               now: DateTime.add(now, 60, :second),
               github_adapter: GitHubAdapter
             )

    assert adopted.job.status == :succeeded

    assert Repo.aggregate(
             from(event in AuditEvent,
               where:
                 event.target_id == ^reservation.id and
                   event.action == "manual_reservation.adopted"
             ),
             :count
           ) == 1
  end

  test "stale reservation expiration is deterministic and bounded to one hundred rows" do
    graph = fixture_graph()
    initial_now = future_now()

    jobs =
      [
        graph.job
        | Enum.map(1..100, fn index ->
            {:ok, job} =
              ControlPlane.enqueue_job(%{
                work_item_id: graph.work_item.id,
                repository_id: graph.repository.id,
                kind: :agent,
                payload: %{
                  "prompt" => "Expire reservation #{index}",
                  "branch" => "codex/rp-expiration-#{index}-#{System.unique_integer([:positive])}",
                  "baseSha" => graph.base_sha,
                  "pull_request" => %{
                    "title" => "Expiration #{index}",
                    "body" => "Bounded expiration test."
                  },
                  "routing" => %{"repository" => graph.repository.full_name}
                }
              })

            job
          end)
      ]

    reservations =
      jobs
      |> Enum.with_index()
      |> Enum.map(fn {job, index} ->
        {:ok, reservation} =
          ManualCoordination.reserve_job(job.id, "owner",
            now: DateTime.add(initial_now, index, :second),
            reservation_seconds: 60
          )

        reservation
      end)

    newest = List.last(reservations)
    sweep_now = DateTime.add(initial_now, 1_000, :second)

    assert {:ok, 100} = ManualCoordination.expire_stale_reservations(sweep_now)
    assert Repo.get!(ManualReservation, newest.id).status == :active
    assert {:ok, 1} = ManualCoordination.expire_stale_reservations(sweep_now)
    assert Repo.get!(ManualReservation, newest.id).status == :expired
    assert {:ok, 0} = ManualCoordination.expire_stale_reservations(sweep_now)
  end

  test "head mismatch retains the job for reconciliation and permits a corrected handoff" do
    graph = fixture_graph()
    now = future_now()
    submitted_sha = String.duplicate("b", 40)
    remote_sha = String.duplicate("c", 40)
    {:ok, reservation} = ManualCoordination.reserve_job(graph.job.id, "owner", now: now)

    assert {:error, :github_branch_head_mismatch} =
             ManualCoordination.submit_handoff(
               reservation.id,
               "owner",
               handoff(submitted_sha),
               %{test_pid: self(), branch_head: {:ok, {:present, remote_sha}}, reconcile: :success},
               now: now,
               github_adapter: GitHubAdapter
             )

    failed = Repo.get!(ManualReservation, reservation.id)
    assert failed.status == :reconciliation_required
    assert failed.last_error_code == "github_branch_head_mismatch"
    assert failed.handoff == %{}
    assert failed.handoff_digest == nil
    assert Repo.get!(Job, graph.job.id).status == :reserved

    assert {:ok, completed} =
             ManualCoordination.submit_handoff(
               reservation.id,
               "owner",
               handoff(remote_sha),
               %{test_pid: self(), branch_head: {:ok, {:present, remote_sha}}, reconcile: :success},
               now: now,
               github_adapter: GitHubAdapter
             )

    assert completed.job.status == :succeeded
  end

  test "ambiguous draft PR result preserves only bounded handoff and a sanitized code" do
    graph = fixture_graph()
    now = future_now()
    commit_sha = String.duplicate("b", 40)
    handoff = handoff(commit_sha)
    {:ok, reservation} = ManualCoordination.reserve_job(graph.job.id, "owner", now: now)

    assert {:error, :ambiguous_github_pull_request_response} =
             ManualCoordination.submit_handoff(
               reservation.id,
               "owner",
               handoff,
               %{
                 test_pid: self(),
                 branch_head: {:ok, {:present, commit_sha}},
                 reconcile: {:error, {:ambiguous_github_pull_request_response, %{secret: "no"}}}
               },
               now: now,
               github_adapter: GitHubAdapter
             )

    failed = Repo.get!(ManualReservation, reservation.id)
    assert failed.status == :reconciliation_required
    assert failed.handoff == %{}
    assert failed.handoff_digest == ManualHandoff.digest(handoff)
    assert failed.last_error_code == "ambiguous_github_pull_request_response"
    refute inspect(failed) =~ "secret"
  end

  test "a validated PR reference mismatch can be corrected without releasing the job" do
    graph = fixture_graph()
    now = future_now()
    commit_sha = String.duplicate("b", 40)
    {:ok, reservation} = ManualCoordination.reserve_job(graph.job.id, "owner", now: now)
    client = %{test_pid: self(), branch_head: {:ok, {:present, commit_sha}}, reconcile: :success}

    assert {:error, :github_pull_request_reference_mismatch} =
             ManualCoordination.submit_handoff(
               reservation.id,
               "owner",
               handoff(commit_sha, 41),
               client,
               now: now,
               github_adapter: GitHubAdapter
             )

    failed = Repo.get!(ManualReservation, reservation.id)
    assert failed.status == :reconciliation_required
    assert failed.handoff_digest == nil
    assert Repo.get!(Job, graph.job.id).status == :reserved

    assert {:ok, completed} =
             ManualCoordination.submit_handoff(
               reservation.id,
               "owner",
               handoff(commit_sha, 42),
               client,
               now: now,
               github_adapter: GitHubAdapter
             )

    assert completed.pull_request.number == 42
  end

  test "a branch move after PR reconciliation prevents database completion" do
    graph = fixture_graph()
    now = future_now()
    commit_sha = String.duplicate("b", 40)
    changed_sha = String.duplicate("c", 40)
    {:ok, reservation} = ManualCoordination.reserve_job(graph.job.id, "owner", now: now)
    {:ok, branch_states} = Agent.start_link(fn -> [commit_sha, changed_sha] end)

    branch_head = fn _reservation ->
      Agent.get_and_update(branch_states, fn [sha | rest] -> {{:ok, {:present, sha}}, rest} end)
    end

    assert {:error, :github_branch_changed_after_reconciliation} =
             ManualCoordination.submit_handoff(
               reservation.id,
               "owner",
               handoff(commit_sha),
               %{test_pid: self(), branch_head: branch_head, reconcile: :success},
               now: now,
               github_adapter: GitHubAdapter
             )

    failed = Repo.get!(ManualReservation, reservation.id)
    assert failed.status == :reconciliation_required
    assert failed.last_error_code == "github_branch_changed_after_reconciliation"
    assert Repo.get!(Job, graph.job.id).status == :reserved
  end

  test "secret keys and credential material are rejected before reconciliation" do
    graph = fixture_graph()
    now = future_now()
    {:ok, reservation} = ManualCoordination.reserve_job(graph.job.id, "owner", now: now)

    secret_key_handoff =
      handoff(String.duplicate("b", 40))
      |> Map.put("token", "github_pat_abcdefghijklmnopqrstuvwxyz123456")

    assert {:error, :secret_material} =
             ManualCoordination.submit_handoff(
               reservation.id,
               "owner",
               secret_key_handoff,
               %{test_pid: self(), branch_head: {:error, :must_not_run}, reconcile: :must_not_run},
               now: now,
               github_adapter: GitHubAdapter
             )

    material_handoff =
      handoff(String.duplicate("b", 40))
      |> Map.put("tests", ["authorization: Bearer abcdefghijklmnopqrstuvwxyz"])

    assert {:error, :secret_material} =
             ManualCoordination.submit_handoff(
               reservation.id,
               "owner",
               material_handoff,
               %{test_pid: self(), branch_head: {:error, :must_not_run}, reconcile: :must_not_run},
               now: now,
               github_adapter: GitHubAdapter
             )

    assert Repo.get!(ManualReservation, reservation.id).status == :active
    refute_receive {:manual_github_branch_head, _reservation_id}
  end

  test "release fails closed after a remote side effect and succeeds only at the trusted base" do
    graph = fixture_graph()
    now = future_now()
    {:ok, reservation} = ManualCoordination.reserve_job(graph.job.id, "owner", now: now)
    changed_sha = String.duplicate("b", 40)

    assert {:error, :remote_branch_has_changes} =
             ManualCoordination.release_reservation(
               reservation.id,
               "owner",
               %{test_pid: self(), branch_head: {:ok, {:present, changed_sha}}, reconcile: :unused},
               now: now,
               github_adapter: GitHubAdapter
             )

    failed = Repo.get!(ManualReservation, reservation.id)
    assert failed.status == :reconciliation_required
    assert failed.last_error_code == "remote_branch_has_changes"
    assert Repo.get!(Job, graph.job.id).status == :reserved

    assert {:ok, released} =
             ManualCoordination.release_reservation(
               reservation.id,
               "owner",
               %{
                 test_pid: self(),
                 branch_head: {:ok, {:present, graph.base_sha}},
                 reconcile: :unused
               },
               now: now,
               github_adapter: GitHubAdapter
             )

    assert released.reservation.status == :released
    assert released.job.status == :queued

    assert {:ok, second_attempt} =
             ManualCoordination.reserve_job(graph.job.id, "owner", now: now)

    assert second_attempt.attempt_number == 2
  end

  test "a branch move during release confirmation keeps the reservation fenced" do
    graph = fixture_graph()
    now = future_now()
    changed_sha = String.duplicate("b", 40)
    {:ok, reservation} = ManualCoordination.reserve_job(graph.job.id, "owner", now: now)
    {:ok, branch_states} = Agent.start_link(fn -> [graph.base_sha, changed_sha] end)

    branch_head = fn _reservation ->
      Agent.get_and_update(branch_states, fn [sha | rest] -> {{:ok, {:present, sha}}, rest} end)
    end

    assert {:error, :remote_branch_changed_during_release} =
             ManualCoordination.release_reservation(
               reservation.id,
               "owner",
               %{test_pid: self(), branch_head: branch_head, reconcile: :unused},
               now: now,
               github_adapter: GitHubAdapter
             )

    failed = Repo.get!(ManualReservation, reservation.id)
    assert failed.status == :reconciliation_required
    assert failed.last_error_code == "remote_branch_changed_during_release"
    assert Repo.get!(Job, graph.job.id).status == :reserved
  end

  test "cancel requires an absent or untouched assigned branch" do
    graph = fixture_graph()
    now = future_now()
    {:ok, reservation} = ManualCoordination.reserve_job(graph.job.id, "owner", now: now)

    assert {:ok, canceled} =
             ManualCoordination.cancel_reservation(
               reservation.id,
               "owner",
               %{test_pid: self(), branch_head: {:ok, :absent}, reconcile: :unused},
               now: now,
               github_adapter: GitHubAdapter
             )

    assert canceled.reservation.status == :canceled
    assert canceled.job.status == :canceled
  end

  defp fixture_graph do
    suffix = System.unique_integer([:positive])
    base_sha = String.duplicate("a", 40)
    branch = "codex/rp-#{suffix}"

    {:ok, project} =
      ControlPlane.create_project(%{name: "Manual #{suffix}", slug: "manual-#{suffix}"})

    {:ok, repository} =
      ControlPlane.create_repository(%{
        project_id: project.id,
        provider: :github,
        full_name: "owner/manual-#{suffix}",
        github_repository_id: suffix,
        clone_url: "https://github.com/owner/manual-#{suffix}.git"
      })

    {:ok, work_item} =
      ControlPlane.create_work_item(%{
        project_id: project.id,
        tracker_kind: :linear,
        external_id: "manual-external-#{suffix}",
        identifier: "MAN-#{suffix}",
        title: "Manual handoff",
        state: "Todo"
      })

    {:ok, job} =
      ControlPlane.enqueue_job(%{
        work_item_id: work_item.id,
        repository_id: repository.id,
        kind: :agent,
        payload: %{
          "prompt" => "Implement the assigned change",
          "branch" => branch,
          "baseSha" => base_sha,
          "pull_request" => %{
            "title" => "MAN-#{suffix}: Manual handoff",
            "body" => "Deterministic draft pull request body."
          },
          "routing" => %{"repository" => repository.full_name}
        }
      })

    %{
      project: project,
      repository: repository,
      work_item: work_item,
      job: job,
      base_sha: base_sha,
      branch: branch
    }
  end

  defp handoff(commit_sha, pull_request_number \\ nil) do
    %{
      "summary" => "Implemented and verified the requested change.",
      "tests" => ["mix test"],
      "decisions" => ["Kept merge outside the manual workflow."],
      "blockers" => [],
      "artifacts" => [%{"label" => "test report", "reference" => "artifacts/test-report.txt"}],
      "commit" => commit_sha
    }
    |> then(fn handoff ->
      if pull_request_number,
        do: Map.put(handoff, "pullRequestNumber", pull_request_number),
        else: handoff
    end)
  end

  defp future_now, do: DateTime.add(DateTime.utc_now(), 1, :second)

  defp database_clock! do
    assert {:ok, %{rows: [[%DateTime{} = now]]}} =
             SQL.query(Repo, "SELECT clock_timestamp()", [])

    now
  end

  defp between?(value, lower, upper) do
    DateTime.compare(value, lower) in [:eq, :gt] and
      DateTime.compare(value, upper) in [:eq, :lt]
  end
end

defmodule SymphonyElixir.ControlPlane.ManualGitHubTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.ControlPlane.ManualGitHub
  alias SymphonyElixir.ControlPlane.ManualReservation
  alias SymphonyElixir.GitHubApp.Client

  setup_all do
    private_key = :public_key.generate_key({:rsa, 2048, 65_537})
    pem_entry = :public_key.pem_entry_encode(:RSAPrivateKey, private_key)
    %{private_key_pem: [pem_entry] |> :public_key.pem_encode() |> IO.iodata_to_binary()}
  end

  test "treats a 404 as branch absence only after proving repository access", %{
    private_key_pem: pem
  } do
    repository_id = 1_234_567
    repository_full_name = "example/manual"
    base_sha = String.duplicate("a", 40)

    responses = [
      installation_token_response(repository_id, repository_full_name),
      %{status: 404, body: %{}},
      installation_token_response(repository_id, repository_full_name),
      %{
        status: 200,
        body: %{"ref" => "refs/heads/main", "object" => %{"sha" => base_sha}}
      }
    ]

    {:ok, response_queue} = Agent.start_link(fn -> responses end)

    request_fun = fn _opts ->
      Agent.get_and_update(response_queue, fn
        [response | rest] -> {{:ok, response}, rest}
        [] -> {{:error, :unexpected_request}, []}
      end)
    end

    assert {:ok, client} =
             Client.new(
               app_id: "Iv1.manual-test",
               installation_id: 123,
               private_key_pem: pem,
               request_fun: request_fun
             )

    reservation = %ManualReservation{
      repository_full_name: repository_full_name,
      github_repository_id: repository_id,
      branch: "codex/manual-test",
      base_branch: "main"
    }

    assert {:ok, :absent} = ManualGitHub.branch_head(client, reservation)
    assert Agent.get(response_queue, & &1) == []
  end

  defp installation_token_response(repository_id, repository_full_name) do
    %{
      status: 201,
      body: %{
        "token" => "manual-installation-token-value",
        "expires_at" => "2027-08-24T13:00:00Z",
        "permissions" => %{"contents" => "read"},
        "repository_selection" => "selected",
        "repositories" => [%{"id" => repository_id, "full_name" => repository_full_name}]
      }
    }
  end
end

defmodule SymphonyElixir.ControlPlane.ManualCoordinationConcurrencyTest do
  use ExUnit.Case, async: false

  import Ecto.Query

  alias Ecto.Adapters.SQL.Sandbox
  alias SymphonyElixir.ControlPlane
  alias SymphonyElixir.ControlPlane.Job
  alias SymphonyElixir.ControlPlane.ManualCoordination
  alias SymphonyElixir.ControlPlane.ManualReservation
  alias SymphonyElixir.ControlPlane.OutboxEvent
  alias SymphonyElixir.ControlPlane.Project
  alias SymphonyElixir.ControlPlane.Run
  alias SymphonyElixir.ControlPlane.Worker
  alias SymphonyElixir.DataCase
  alias SymphonyElixir.Repo

  test "two manual reservations racing a worker claim produce exactly one owner" do
    graph = Sandbox.unboxed_run(Repo, &fixture_graph/0)
    on_exit(fn -> cleanup_graph(graph) end)
    now = DateTime.add(DateTime.utc_now(), 1, :second)
    parent = self()

    operations = [
      fn -> ManualCoordination.reserve_job(graph.job.id, "operator-one", now: now) end,
      fn -> ManualCoordination.reserve_job(graph.job.id, "operator-two", now: now) end,
      fn ->
        ControlPlane.claim_next_job(
          graph.worker.id,
          graph.worker.credential_generation,
          "worker/session",
          now: now
        )
      end
    ]

    tasks =
      Enum.map(operations, fn operation ->
        Task.async(fn ->
          :ok = Sandbox.checkout(Repo, sandbox: false)

          try do
            send(parent, {:ready, self()})

            receive do
              :go -> operation.()
            after
              5_000 -> {:error, :barrier_timeout}
            end
          after
            Sandbox.checkin(Repo)
          end
        end)
      end)

    task_pids = Enum.map(tasks, & &1.pid)
    Enum.each(task_pids, fn pid -> assert_receive {:ready, ^pid}, 5_000 end)
    Enum.each(task_pids, &send(&1, :go))
    results = Enum.map(tasks, &Task.await(&1, 5_000))

    manual_successes = Enum.count(results, &match?({:ok, %ManualReservation{}}, &1))

    worker_successes =
      Enum.count(results, &match?({:ok, %{job: %Job{}, run: %Run{}, lease_token: _token}}, &1))

    assert manual_successes + worker_successes == 1

    {reservation_count, run_count, job_status} =
      Sandbox.unboxed_run(Repo, fn ->
        {
          Repo.aggregate(
            from(reservation in ManualReservation, where: reservation.job_id == ^graph.job.id),
            :count
          ),
          Repo.aggregate(from(run in Run, where: run.job_id == ^graph.job.id), :count),
          Repo.get!(Job, graph.job.id).status
        }
      end)

    if manual_successes == 1 do
      assert {reservation_count, run_count, job_status} == {1, 0, :reserved}
    else
      assert {reservation_count, run_count, job_status} == {0, 1, :running}
    end
  end

  defp fixture_graph do
    suffix = System.unique_integer([:positive])
    base_sha = String.duplicate("a", 40)

    {:ok, project} =
      ControlPlane.create_project(%{name: "Manual Race #{suffix}", slug: "manual-race-#{suffix}"})

    {:ok, repository} =
      ControlPlane.create_repository(%{
        project_id: project.id,
        provider: :github,
        full_name: "owner/manual-race-#{suffix}",
        github_repository_id: suffix,
        clone_url: "https://github.com/owner/manual-race-#{suffix}.git"
      })

    {:ok, work_item} =
      ControlPlane.create_work_item(%{
        project_id: project.id,
        tracker_kind: :linear,
        external_id: "manual-race-external-#{suffix}",
        identifier: "MR-#{suffix}",
        title: "Reservation race",
        state: "Todo"
      })

    {:ok, worker} =
      ControlPlane.register_worker(%{
        name: "manual-race-worker-#{suffix}",
        host: "manual-race-host-#{suffix}",
        platform: "linux",
        status: :online,
        draining: false,
        registered_credential_generation: 1,
        capabilities: [],
        repository_ids: [repository.id],
        credential: "#{String.duplicate("r", 48)}-#{suffix}"
      })

    {:ok, job} =
      ControlPlane.enqueue_job(%{
        work_item_id: work_item.id,
        repository_id: repository.id,
        kind: :agent,
        payload: %{
          "branch" => "codex/mr-#{suffix}",
          "baseSha" => base_sha,
          "pull_request" => %{"title" => "MR-#{suffix}", "body" => "Race test body"},
          "routing" => %{"repository" => repository.full_name}
        }
      })

    %{project: project, job: job, worker: worker}
  end

  defp cleanup_graph(graph) do
    Sandbox.unboxed_run(Repo, fn ->
      reservation_ids =
        Repo.all(
          from(reservation in ManualReservation,
            where: reservation.job_id == ^graph.job.id,
            select: reservation.id
          )
        )

      aggregate_ids = [graph.job.id | reservation_ids]
      Repo.delete_all(from(event in OutboxEvent, where: event.aggregate_id in ^aggregate_ids))

      DataCase.delete_audit_events!(
        from(event in SymphonyElixir.ControlPlane.AuditEvent,
          where: event.target_id in ^aggregate_ids
        )
      )

      Repo.delete_all(from(job in Job, where: job.id == ^graph.job.id))
      Repo.delete!(Repo.get!(Project, graph.project.id))
      Repo.delete_all(from(worker in Worker, where: worker.id == ^graph.worker.id))
    end)
  end
end
