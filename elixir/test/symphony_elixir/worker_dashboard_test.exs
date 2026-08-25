defmodule SymphonyElixir.WorkerDashboardTest do
  use SymphonyElixir.DataCase, async: false

  import Ecto.Query
  import Plug.Conn
  import Plug.Test

  alias SymphonyElixir.ControlPlane
  alias SymphonyElixir.ControlPlane.AuditEvent
  alias SymphonyElixir.ControlPlane.Worker
  alias SymphonyElixirWeb.ControlPlaneDashboardController

  test "dashboard drain and resume are confirmed, operator-bound, and rotation-generation safe" do
    {:ok, worker} =
      ControlPlane.register_worker(%{
        name: "dashboard-worker-#{System.unique_integer([:positive])}",
        host: "dashboard-worker.test",
        platform: "linux",
        status: :online,
        draining: false,
        registered_credential_generation: 1,
        capabilities: ["test"],
        max_concurrency: 1,
        credential: "dashboard-worker-#{String.duplicate("d", 48)}"
      })

    unconfirmed =
      operator_conn(:post, "/control-plane/workers/#{worker.id}/draining")
      |> ControlPlaneDashboardController.set_worker_draining(%{
        "worker_id" => worker.id,
        "state" => "drain"
      })

    assert unconfirmed.status == 422
    refute Repo.get!(Worker, worker.id).draining

    drained =
      operator_conn(:post, "/control-plane/workers/#{worker.id}/draining")
      |> ControlPlaneDashboardController.set_worker_draining(%{
        "worker_id" => worker.id,
        "state" => "drain",
        "confirm_worker_action" => "yes",
        "operator" => "attacker"
      })

    assert drained.status == 302
    assert Repo.get!(Worker, worker.id).draining

    assert Repo.one!(
             from(event in AuditEvent,
               where: event.target_id == ^worker.id and event.action == "worker.draining_enabled",
               select: event.actor
             )
           ) == "owner@example.test"

    resumed =
      operator_conn(:post, "/control-plane/workers/#{worker.id}/draining")
      |> ControlPlaneDashboardController.set_worker_draining(%{
        "worker_id" => worker.id,
        "state" => "resume",
        "confirm_worker_action" => "yes"
      })

    assert resumed.status == 302
    refute Repo.get!(Worker, worker.id).draining

    {:ok, %{worker: rotated}} =
      ControlPlane.rotate_worker_credential(worker.id, "owner@example.test")

    assert rotated.credential_generation > rotated.registered_credential_generation

    premature_resume =
      operator_conn(:post, "/control-plane/workers/#{worker.id}/draining")
      |> ControlPlaneDashboardController.set_worker_draining(%{
        "worker_id" => worker.id,
        "state" => "resume",
        "confirm_worker_action" => "yes"
      })

    assert premature_resume.status == 409

    assert premature_resume.resp_body ==
             "The current worker credential must register successfully before resume."

    assert Repo.get!(Worker, worker.id).draining
  end

  test "dashboard rejects malformed worker identifiers and unknown action words" do
    invalid_identifier =
      operator_conn(:post, "/control-plane/workers/not-a-uuid/draining")
      |> ControlPlaneDashboardController.set_worker_draining(%{
        "worker_id" => "not-a-uuid",
        "state" => "drain",
        "confirm_worker_action" => "yes"
      })

    assert invalid_identifier.status == 400
    assert invalid_identifier.resp_body == "Invalid worker identifier."

    unknown_action =
      operator_conn(:post, "/control-plane/workers/#{Ecto.UUID.generate()}/draining")
      |> ControlPlaneDashboardController.set_worker_draining(%{
        "worker_id" => Ecto.UUID.generate(),
        "state" => "rotate",
        "confirm_worker_action" => "yes"
      })

    assert unknown_action.status == 422
    assert unknown_action.resp_body == "Worker action must be exactly drain or resume."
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
