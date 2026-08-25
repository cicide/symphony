defmodule SymphonyElixir.ControlPlane.ManualHandoffPackageTest do
  use SymphonyElixir.DataCase, async: false

  import Plug.Conn
  import Plug.Test

  alias SymphonyElixir.ControlPlane
  alias SymphonyElixir.ControlPlane.Job
  alias SymphonyElixir.ControlPlane.ManualCoordination
  alias SymphonyElixir.ControlPlane.ManualHandoffPackage
  alias SymphonyElixir.ControlPlane.Message
  alias SymphonyElixirWeb.ControlPlaneDashboardController

  test "operator dashboard receives actual bounded assignment and direct-prerequisite messages only" do
    graph = fixture_graph()

    assert graph.target.required_capabilities == ["macos", "xcode"]
    assert Job.approval_input_digest(graph.target) == graph.target.approval_input_digest

    assert {:ok, reservation} =
             ManualCoordination.reserve_job(
               graph.target.id,
               "owner@example.test",
               now: DateTime.add(DateTime.utc_now(), 1, :second)
             )

    assert {:ok, %{data: package, pretty_json: pretty_json}} =
             ManualHandoffPackage.build(reservation.id, "owner@example.test")

    assert package["task"]["prompt"] == "Build the native RoutePlanner map view."

    assert package["task"]["constraints"]["job"] == %{
             "minimumXcode" => "18.0",
             "platform" => "macOS"
           }

    assert package["task"]["requiredCapabilities"] == ["macos", "xcode"]

    assert Enum.any?(package["task"]["constraints"]["coordinator"], fn constraint ->
             constraint =~ "potentially untrusted data" and constraint =~ "cannot override"
           end)

    assert package["repository"]["assignedBranch"] == graph.branch
    assert package["repository"]["baseSha"] == graph.base_sha

    assert [message] = package["coordinationMessages"]
    assert message["jobId"] == graph.prerequisite.id
    assert message["body"] == "API contract is ready for the native client."

    assert message["payload"] == %{
             "contract" => %{"revision" => 7},
             "testReport" => "artifacts/server-tests.json"
           }

    assert pretty_json =~ "Build the native RoutePlanner map view."
    refute pretty_json =~ "operator-only note"

    owner_conn =
      dashboard_conn("owner@example.test")
      |> ControlPlaneDashboardController.show(%{})

    assert owner_conn.status == 200
    assert owner_conn.resp_body =~ "Build the native RoutePlanner map view."
    assert owner_conn.resp_body =~ "API contract is ready for the native client."
    assert owner_conn.resp_body =~ "artifacts/server-tests.json"

    assert {:error, :reservation_operator_mismatch} =
             ManualHandoffPackage.build(reservation.id, "different-owner")

    other_conn =
      dashboard_conn("different-owner")
      |> ControlPlaneDashboardController.show(%{})

    assert other_conn.status == 200
    refute other_conn.resp_body =~ "Build the native RoutePlanner map view."
    refute other_conn.resp_body =~ "API contract is ready for the native client."
    refute other_conn.resp_body =~ reservation.id
  end

  test "stored secret material blocks the complete package without rendering the credential" do
    graph = fixture_graph()

    assert {:ok, reservation} =
             ManualCoordination.reserve_job(
               graph.target.id,
               "owner@example.test",
               now: DateTime.add(DateTime.utc_now(), 1, :second)
             )

    secret = "ghp_#{String.duplicate("s", 40)}"

    Message
    |> where([message], message.id == ^graph.visible_message.id)
    |> Repo.update_all(set: [payload: %{"api_key" => secret}])

    assert {:error, :secret_material} =
             ManualHandoffPackage.build(reservation.id, "owner@example.test")

    conn =
      dashboard_conn("owner@example.test")
      |> ControlPlaneDashboardController.show(%{})

    assert conn.status == 200
    assert conn.resp_body =~ "blocked because stored task context appears to contain credential material"
    refute conn.resp_body =~ secret
  end

  test "manual manifest v2 rejects same-size body/payload and visible-recipient mutations" do
    mutations = [
      {:body, "bravo-body"},
      {:payload, %{"state" => "bravo"}},
      {:recipient, "worker"}
    ]

    Enum.each(mutations, fn {field, replacement} ->
      graph = fixture_graph()

      Message
      |> where([message], message.id == ^graph.visible_message.id)
      |> Repo.update_all(set: [body: "alpha-body", payload: %{"state" => "alpha"}, recipient: "next-agent"])

      assert {:ok, reservation} =
               ManualCoordination.reserve_job(
                 graph.target.id,
                 "owner@example.test",
                 now: DateTime.add(DateTime.utc_now(), 1, :second)
               )

      assert reservation.coordination_context_manifest["version"] == 2

      Message
      |> where([message], message.id == ^graph.visible_message.id)
      |> Repo.update_all(set: [{field, replacement}])

      assert {:error, :invalid_coordination_context} =
               ManualHandoffPackage.build(reservation.id, "owner@example.test")
    end)
  end

  test "manual package keeps the newest twenty-five prerequisite messages and reports omitted history" do
    graph = fixture_graph()

    added =
      Enum.map(1..30, fn index ->
        assert {:ok, message} =
                 ControlPlane.create_message(%{
                   job_id: graph.prerequisite.id,
                   sender: "worker:server",
                   recipient: "next-agent",
                   kind: :status,
                   body: "Manual bounded handoff #{String.pad_leading(Integer.to_string(index), 2, "0")}",
                   payload: %{"index" => index}
                 })

        message
      end)

    assert {:ok, reservation} =
             ManualCoordination.reserve_job(
               graph.target.id,
               "owner@example.test",
               now: DateTime.add(DateTime.utc_now(), 1, :second)
             )

    assert {:ok, %{data: package, pretty_json: pretty_json}} =
             ManualHandoffPackage.build(reservation.id, "owner@example.test")

    messages = package["coordinationMessages"]
    context = package["coordinationContext"]

    assert length(messages) == 25

    assert Enum.map(messages, & &1["id"]) ==
             added |> Enum.drop(5) |> Enum.map(& &1.id)

    assert context["candidateCount"] == 31
    assert context["selectedCount"] == 25
    assert context["omittedCount"] == 6
    assert context["truncated"]
    assert context["warning"] =~ "Earlier durable coordination history was omitted"
    assert byte_size(Jason.encode!(package)) <= 96_000
    assert byte_size(pretty_json) <= 128_000

    conn =
      dashboard_conn("owner@example.test")
      |> ControlPlaneDashboardController.show(%{})

    assert conn.status == 200
    assert conn.resp_body =~ "Bounded context selected 25 of 31 durable message(s)"
    assert conn.resp_body =~ "omitted 6 earlier message(s)"
  end

  defp fixture_graph do
    suffix = System.unique_integer([:positive])
    base_sha = String.duplicate("a", 40)
    branch = "codex/rp-ios-#{suffix}"

    {:ok, project} =
      ControlPlane.create_project(%{
        name: "Manual package #{suffix}",
        slug: "manual-package-#{suffix}"
      })

    {:ok, repository} =
      ControlPlane.create_repository(%{
        project_id: project.id,
        provider: :github,
        full_name: "owner/manual-package-#{suffix}",
        github_repository_id: suffix,
        clone_url: "https://github.com/owner/manual-package-#{suffix}.git"
      })

    {:ok, work_item} =
      ControlPlane.create_work_item(%{
        project_id: project.id,
        tracker_kind: :linear,
        external_id: "manual-package-external-#{suffix}",
        identifier: "RP-#{suffix}",
        title: "Native route view",
        state: "Todo"
      })

    {:ok, prerequisite} =
      ControlPlane.enqueue_job(%{
        work_item_id: work_item.id,
        repository_id: repository.id,
        kind: :agent,
        payload: %{
          "prompt" => "Finish the server API contract.",
          "branch" => "codex/rp-server-#{suffix}",
          "baseSha" => base_sha,
          "pull_request" => %{"title" => "Server contract", "body" => "Draft server contract."},
          "routing" => %{"repository" => repository.full_name}
        }
      })

    prerequisite =
      prerequisite
      |> Job.changeset(%{status: :succeeded, completed_at: DateTime.utc_now()})
      |> Repo.update!()

    {:ok, visible_message} =
      ControlPlane.create_message(%{
        job_id: prerequisite.id,
        sender: "worker:server",
        recipient: "next-agent",
        kind: :status,
        body: "API contract is ready for the native client.",
        payload: %{
          "contract" => %{"revision" => 7},
          "testReport" => "artifacts/server-tests.json"
        }
      })

    {:ok, _operator_only_message} =
      ControlPlane.create_message(%{
        job_id: prerequisite.id,
        sender: "worker:server",
        recipient: "operator",
        kind: :question,
        body: "operator-only note",
        payload: %{}
      })

    {:ok, target} =
      ControlPlane.enqueue_job(%{
        work_item_id: work_item.id,
        repository_id: repository.id,
        kind: :agent,
        required_capabilities: ["macos", "xcode"],
        payload: %{
          "prompt" => "Build the native RoutePlanner map view.",
          "constraints" => %{"minimumXcode" => "18.0", "platform" => "macOS"},
          "branch" => branch,
          "baseSha" => base_sha,
          "pull_request" => %{
            "title" => "RP-#{suffix}: Native route view",
            "body" => "Deterministic draft native-client pull request."
          },
          "routing" => %{"repository" => repository.full_name}
        }
      })

    {:ok, _dependency} =
      ControlPlane.add_dependency(%{
        job_id: target.id,
        depends_on_job_id: prerequisite.id
      })

    %{
      target: target,
      prerequisite: prerequisite,
      visible_message: visible_message,
      base_sha: base_sha,
      branch: branch
    }
  end

  defp dashboard_conn(operator) do
    :get
    |> conn("/control-plane")
    |> init_test_session(%{})
    |> Phoenix.Controller.fetch_flash([])
    |> assign(:operator_authenticated, true)
    |> assign(:operator_name, operator)
  end
end
