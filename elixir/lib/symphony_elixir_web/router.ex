defmodule SymphonyElixirWeb.Router do
  @moduledoc """
  Router for Symphony's observability dashboard and HTTP API.
  """

  use Phoenix.Router
  import Phoenix.LiveView.Router

  pipeline :browser do
    plug(:fetch_session)
    plug(:fetch_live_flash)
    plug(:put_root_layout, html: {SymphonyElixirWeb.Layouts, :root})
    plug(:protect_from_forgery)
    plug(:put_secure_browser_headers)
  end

  pipeline :worker_api do
    plug(:accepts, ["json"])
    plug(SymphonyElixirWeb.WorkerAuth)
  end

  pipeline :legacy_refresh do
    plug(:fetch_session)
    plug(:protect_from_forgery)
  end

  scope "/", SymphonyElixirWeb do
    get("/healthz", HealthController, :show)
    get("/dashboard.css", StaticAssetController, :dashboard_css)
    get("/favicon.png", StaticAssetController, :favicon)
    get("/vendor/phoenix_html/phoenix_html.js", StaticAssetController, :phoenix_html_js)
    get("/vendor/phoenix/phoenix.js", StaticAssetController, :phoenix_js)

    get(
      "/vendor/phoenix_live_view/phoenix_live_view.js",
      StaticAssetController,
      :phoenix_live_view_js
    )
  end

  scope "/", SymphonyElixirWeb do
    pipe_through(:browser)

    live("/", DashboardLive, :index)
    get("/control-plane", ControlPlaneDashboardController, :show)

    post(
      "/control-plane/approvals/:approval_id/:decision",
      ControlPlaneDashboardController,
      :decide_approval,
      log: false
    )

    post(
      "/control-plane/manual/jobs/:job_id/reserve",
      ControlPlaneDashboardController,
      :reserve_manual_job,
      log: false
    )

    post(
      "/control-plane/manual/reservations/:reservation_id/handoff",
      ControlPlaneDashboardController,
      :submit_manual_handoff,
      log: false
    )

    post(
      "/control-plane/manual/reservations/:reservation_id/adopt",
      ControlPlaneDashboardController,
      :adopt_manual_handoff,
      log: false
    )

    post(
      "/control-plane/manual/reservations/:reservation_id/release",
      ControlPlaneDashboardController,
      :release_manual_reservation,
      log: false
    )

    post(
      "/control-plane/manual/reservations/:reservation_id/cancel",
      ControlPlaneDashboardController,
      :cancel_manual_reservation,
      log: false
    )

    post(
      "/control-plane/workers/:worker_id/draining",
      ControlPlaneDashboardController,
      :set_worker_draining,
      log: false
    )

    post(
      "/control-plane/jobs/:job_id/messages",
      ControlPlaneDashboardController,
      :post_coordination_message,
      log: false
    )

    post(
      "/control-plane/messages/:message_id/acknowledge",
      ControlPlaneDashboardController,
      :acknowledge_operator_message,
      log: false
    )
  end

  scope "/api/v1/worker", SymphonyElixirWeb do
    pipe_through(:worker_api)

    put("/registration", WorkerController, :registration, log: false)
    post("/heartbeat", WorkerController, :heartbeat, log: false)
    post("/claims", WorkerController, :claim, log: false)
    post("/runs/:run_id/heartbeat", WorkerController, :run_heartbeat, log: false)
    post("/runs/:run_id/events", WorkerController, :run_event, log: false)
    post("/runs/:run_id/messages/query", WorkerController, :coordination_messages, log: false)
    post("/runs/:run_id/messages", WorkerController, :create_coordination_message, log: false)

    post(
      "/runs/:run_id/messages/acknowledge",
      WorkerController,
      :acknowledge_coordination_messages,
      log: false
    )

    post("/runs/:run_id/repository-credentials", WorkerController, :repository_credentials, log: false)

    post("/runs/:run_id/complete", WorkerController, :complete, log: false)
  end

  scope "/", SymphonyElixirWeb do
    get("/api/v1/state", ObservabilityApiController, :state)
  end

  scope "/", SymphonyElixirWeb do
    pipe_through(:legacy_refresh)

    post("/api/v1/refresh", ObservabilityApiController, :refresh, log: false)
  end

  scope "/", SymphonyElixirWeb do
    match(:*, "/", ObservabilityApiController, :method_not_allowed)
    match(:*, "/api/v1/state", ObservabilityApiController, :method_not_allowed)
    match(:*, "/api/v1/refresh", ObservabilityApiController, :method_not_allowed)
    get("/api/v1/:issue_identifier", ObservabilityApiController, :issue)
    match(:*, "/api/v1/:issue_identifier", ObservabilityApiController, :method_not_allowed)
    match(:*, "/*path", ObservabilityApiController, :not_found)
  end
end
