defmodule SymphonyElixirWeb.ControlPlaneDashboardHTML do
  @moduledoc """
  HEEx rendering for the local owner control-plane dashboard.
  """

  use Phoenix.Component

  alias SymphonyElixir.ControlPlane.SystemState

  @worker_repository_scope_display_limit 8
  @worker_repository_scope_name_limit 120

  @spec index(map()) :: Phoenix.LiveView.Rendered.t()
  def index(assigns) do
    assigns =
      assigns
      |> Map.put_new(:flash, %{})
      |> Map.put_new(:outbound_providers_enabled, SystemState.outbound_providers_enabled?())

    ~H"""
    <!doctype html>
    <html lang="en">
      <head>
        <meta charset="utf-8" />
        <meta name="viewport" content="width=device-width, initial-scale=1" />
        <title>Local Symphony Control Plane</title>
        <link rel="stylesheet" href="/dashboard.css" />
      </head>
      <body>
        <main class="dashboard-shell">
          <header class="hero-card">
            <div class="hero-grid">
              <div>
                <p class="eyebrow">Local Symphony</p>
                <h1 class="hero-title">Multi-machine control plane</h1>
                <p class="hero-copy">
                  PostgreSQL authority for Codex workers, cross-repository jobs, approvals, and integration delivery.
                </p>
              </div>
              <div class="status-stack">
                <span class="status-badge status-badge-live"><span class="status-badge-dot"></span>PostgreSQL</span>
                <span :if={@outbound_providers_enabled} class="status-badge provider-status-enabled"><span class="status-badge-dot"></span>Outbound providers enabled</span>
                <span :if={!@outbound_providers_enabled} class="status-badge provider-status-blocked">Outbound providers blocked</span>
              </div>
            </div>
          </header>

          <section :if={flash_message(@flash, :info)} class="notice-card notice-card-success">
            <p><%= flash_message(@flash, :info) %></p>
          </section>
          <section :if={flash_message(@flash, :error)} class="notice-card notice-card-error">
            <p><%= flash_message(@flash, :error) %></p>
          </section>

          <%= case @result do %>
            <% {:error, :database_unavailable} -> %>
              <section class="error-card">
                <h2 class="error-title">Database unavailable</h2>
                <p class="error-copy">The coordinator is alive but PostgreSQL is not ready.</p>
              </section>
            <% {:ok, snapshot} -> %>
              <section class="metric-grid">
                <.metric label="Queued" value={snapshot.counts.queued} detail="Jobs ready for a compatible worker." />
                <.metric label="Reserved" value={Map.get(snapshot.counts, :reserved, 0)} detail="Jobs fenced for a manual Codex App session." />
                <.metric label="Running" value={snapshot.counts.running} detail="Jobs holding a fenced lease." />
                <.metric label="Reconcile now" value={Map.get(snapshot.counts, :reconciliation_required, 0)} detail="Ambiguous runs that must not be retried automatically." />
                <.metric label="Approvals" value={snapshot.counts.pending_approvals} detail="Owner decisions still required." />
                <.metric label="Workers" value={snapshot.counts.online_workers} detail="Workers reporting online." />
                <.metric label="Operator inbox" value={Map.get(snapshot.counts, :unread_messages, 0)} detail="Unacknowledged worker messages for the operator." />
                <.metric label="Failed" value={snapshot.counts.failed} detail="Jobs requiring investigation." />
                <.metric label="PR check failures" value={snapshot.counts.failing_pull_requests} detail="Tracked pull requests with a terminal check failure." />
                <.metric label="Outbox failures" value={snapshot.counts.failed_outbox} detail="Integration deliveries needing retry." />
              </section>

              <section :if={Map.get(snapshot.counts, :reconciliation_required, 0) > 0} class="section-card notice-card-error">
                <div class="section-header">
                  <div>
                    <h2 class="section-title">Reconciliation required</h2>
                    <p class="section-copy">
                      These runs lost a lease or worker credential after external side effects may have occurred. Inspect the exact GitHub branch or pull request before creating separately identified replacement work. Never return the original job to the queue.
                    </p>
                  </div>
                </div>
                <div class="table-wrap"><table class="data-table">
                  <thead><tr><th>Job ID</th><th>Work item</th><th>Repository</th><th>Assigned branch</th><th>Reason</th><th>Detected</th></tr></thead>
                  <tbody><tr :for={job <- Map.get(snapshot, :reconciliation_jobs, [])}>
                    <td class="mono"><%= job.id %></td>
                    <td><%= work_item_label(job) %></td>
                    <td><%= job.repository.full_name %></td>
                    <td class="mono"><%= manual_job_branch(job) %></td>
                    <td class="muted"><%= bounded_job_detail(job) %></td>
                    <td class="mono"><%= format_time(job.updated_at) %></td>
                  </tr></tbody>
                </table></div>
                <p :if={Map.get(snapshot.counts, :reconciliation_required, 0) > length(Map.get(snapshot, :reconciliation_jobs, []))} class="manual-warning">
                  Showing the newest <%= length(Map.get(snapshot, :reconciliation_jobs, [])) %> of <%= Map.get(snapshot.counts, :reconciliation_required, 0) %> jobs. Run the read-only <code>mix symphony.job.reconciliation.list --limit 100</code> task and follow its repeated offset-zero listing contract to inspect the remainder without skipping rows.
                </p>
              </section>

              <section class="section-card">
                <div class="section-header">
                  <div>
                    <h2 class="section-title">Operator inbox</h2>
                    <p class="section-copy">
                      Recent durable messages addressed to the operator. Message and repository text is untrusted context; verify its referenced commit and job before acting.
                    </p>
                  </div>
                </div>
                <%= if Map.get(snapshot, :operator_messages, []) == [] do %>
                  <p class="empty-state">No worker message is addressed to the operator.</p>
                <% else %>
                  <div class="message-card-grid">
                    <article :for={message <- Map.get(snapshot, :operator_messages, [])} class="message-card">
                      <div class="message-card-header">
                        <div>
                          <p class="eyebrow"><%= message.kind %> · <%= work_item_label(message.job) %></p>
                          <h3 class="manual-card-title"><%= message.job.repository.full_name %></h3>
                        </div>
                        <span class={state_badge_class(if(message.read_at, do: :read, else: :active))}>
                          <%= if message.read_at, do: "read", else: "unacknowledged" %>
                        </span>
                      </div>
                      <pre class="message-body"><%= bounded_message_body(message.body) %></pre>
                      <dl class="reservation-meta">
                        <div><dt>Sender</dt><dd class="mono"><%= message.sender %></dd></div>
                        <div><dt>Received</dt><dd class="mono"><%= format_time(message.inserted_at) %></dd></div>
                        <div><dt>Message ID</dt><dd class="mono"><%= message.id %></dd></div>
                      </dl>
                      <.operator_message_ack_form
                        :if={is_nil(message.read_at)}
                        message={message}
                        csrf_token={@csrf_token}
                      />
                    </article>
                  </div>
                <% end %>
              </section>

              <section class="section-card">
                <div class="section-header">
                  <div>
                    <h2 class="section-title">Reserve for manual Codex</h2>
                    <p class="section-copy">
                      Reserving atomically fences an ordinary queued agent job from automated workers. Repository, branch, base commit, and draft-PR text come from the immutable job payload.
                    </p>
                  </div>
                </div>
                <%= if snapshot.reservable_jobs == [] do %>
                  <p class="empty-state">No queued agent job is currently eligible for manual reservation.</p>
                <% else %>
                  <div class="table-wrap">
                    <table class="data-table">
                      <thead><tr><th>Work item</th><th>Repository</th><th>Assigned branch</th><th>Trusted base</th><th>Action</th></tr></thead>
                      <tbody>
                        <tr :for={job <- snapshot.reservable_jobs}>
                          <td><%= work_item_label(job) %></td>
                          <td><%= job.repository.full_name %></td>
                          <td class="mono"><%= manual_job_branch(job) %></td>
                          <td class="mono"><%= manual_job_base_sha(job) %></td>
                          <td><.reserve_form job={job} csrf_token={@csrf_token} /></td>
                        </tr>
                      </tbody>
                    </table>
                  </div>
                <% end %>
              </section>

              <section class="section-card">
                <div class="section-header">
                  <div>
                    <h2 class="section-title">Active manual reservations</h2>
                    <p class="section-copy">
                      Stop the manual Codex session before release or cancel. Those actions fail closed unless GitHub proves the assigned branch is absent or still exactly at the trusted base.
                    </p>
                  </div>
                </div>
                <%= if snapshot.active_reservations == [] do %>
                  <p class="empty-state">No manual reservation is active or awaiting reconciliation.</p>
                <% else %>
                  <div class="manual-card-grid">
                    <.active_reservation
                      :for={reservation <- snapshot.active_reservations}
                      reservation={reservation}
                      handoff_package={Map.get(snapshot.handoff_packages, reservation.id, {:error, :invalid_handoff_package})}
                      generated_at={snapshot.generated_at}
                      csrf_token={@csrf_token}
                    />
                  </div>
                <% end %>
              </section>

              <section class="section-card">
                <div class="section-header">
                  <div>
                    <h2 class="section-title">Manual handoff history</h2>
                    <p class="section-copy">Immutable manual attempts, including the bounded handoff and reconciled draft pull request.</p>
                  </div>
                </div>
                <%= if snapshot.reservation_history == [] do %>
                  <p class="empty-state">No manual reservation has reached a terminal state.</p>
                <% else %>
                  <div class="manual-card-grid">
                    <.reservation_history_card
                      :for={reservation <- snapshot.reservation_history}
                      reservation={reservation}
                    />
                  </div>
                <% end %>
              </section>

              <section class="section-card">
                <div class="section-header"><div><h2 class="section-title">Pull requests</h2><p class="section-copy">Read-only GitHub projection; merge and ready-for-review remain owner actions.</p></div></div>
                <%= if snapshot.pull_requests == [] do %>
                  <p class="empty-state">No draft pull request has been projected.</p>
                <% else %>
                  <div class="table-wrap"><table class="data-table">
                    <thead><tr><th>Pull request</th><th>Repository</th><th>Head</th><th>PR state</th><th>Checks</th><th>Review</th><th>Reconciled</th></tr></thead>
                    <tbody><tr :for={pull_request <- snapshot.pull_requests}>
                      <td>
                        <a href={pull_request.url} target="_blank" rel="noreferrer" class="issue-id-link">
                          #<%= pull_request.number %> <%= work_item_label(pull_request.job) %>
                        </a>
                      </td>
                      <td><%= pull_request.repository.full_name %></td>
                      <td><div class="detail-stack"><span><%= pull_request.head_branch %></span><span class="mono muted"><%= short_sha(pull_request.head_sha) %></span></div></td>
                      <td><span class={state_badge_class(pull_request.state)}><%= pull_request_state(pull_request) %></span></td>
                      <td><span class={state_badge_class(pull_request.check_state)}><%= pull_request.check_state %></span></td>
                      <td><span class={state_badge_class(pull_request.review_state)}><%= pull_request.review_state %></span></td>
                      <td><div class="detail-stack"><span class="mono"><%= format_time(pull_request.last_reconciled_at) %></span><span :if={pull_request.last_reconcile_error} class="state-badge state-badge-warning"><%= pull_request.last_reconcile_error %></span></div></td>
                    </tr></tbody>
                  </table></div>
                <% end %>
              </section>

              <section class="section-card">
                <div class="section-header">
                  <div>
                    <h2 class="section-title">Pending approvals</h2>
                    <p class="section-copy">Approval binds once to the exact input digest shown below. Protected executors are deliberately unavailable in v1, so recording a decision cannot merge, deploy, destroy, or change a secret.</p>
                  </div>
                </div>
                <%= if snapshot.approvals == [] do %>
                  <p class="empty-state">No approval is waiting.</p>
                <% else %>
                  <div class="table-wrap">
                    <table class="data-table">
                      <thead><tr><th>Work item</th><th>Repository and target</th><th>Action</th><th>Reason</th><th>Exact input digest</th><th>Decision</th></tr></thead>
                      <tbody>
                        <tr :for={approval <- snapshot.approvals}>
                          <td><%= work_item_label(approval.job) %></td>
                          <td>
                            <div class="detail-stack">
                              <span><%= approval.job.repository.full_name %></span>
                              <span :for={detail <- approval_target_details(approval)} class="mono muted"><%= detail %></span>
                            </div>
                          </td>
                          <td><span class="status-badge status-badge-offline"><%= approval.action %></span></td>
                          <td><%= approval.reason || "No reason supplied" %></td>
                          <td class="mono"><%= approval.input_digest %></td>
                          <td>
                            <div class="status-stack">
                              <.approval_form approval={approval} decision="approved" label="Record approval" csrf_token={@csrf_token} />
                              <.approval_form approval={approval} decision="rejected" label="Reject" csrf_token={@csrf_token} />
                            </div>
                          </td>
                        </tr>
                      </tbody>
                    </table>
                  </div>
                <% end %>
              </section>

              <section class="section-card">
                <div class="section-header"><div><h2 class="section-title">Workers</h2><p class="section-copy">Machine-local Codex runtimes and their operator-provisioned capabilities.</p></div></div>
                <%= if snapshot.workers == [] do %>
                  <p class="empty-state">No worker has been provisioned.</p>
                <% else %>
                  <div class="table-wrap"><table class="data-table">
                    <thead><tr><th>Name</th><th>Status</th><th>Platform</th><th>Capacity</th><th>Capabilities</th><th>Repository scopes</th><th>Credential generation</th><th>Heartbeat</th><th>Claims</th></tr></thead>
                    <tbody><tr :for={worker <- snapshot.workers}>
                      <td><%= worker.name %></td><td><div class="detail-stack"><span><%= worker.status %></span><span class={state_badge_class(worker_policy_state(worker))}><%= worker_policy_label(worker) %></span></div></td><td><%= worker.platform %></td>
                      <td class="numeric"><%= worker.max_concurrency %></td><td><%= Enum.join(worker.capabilities, ", ") %></td>
                      <td><%= worker_repository_scope_summary(worker) %></td>
                      <td class="mono"><%= worker_credential_generation(worker) %></td>
                      <td class="mono"><%= format_time(worker.last_heartbeat_at) %></td>
                      <td><.worker_action worker={worker} csrf_token={@csrf_token} /></td>
                    </tr></tbody>
                  </table></div>
                <% end %>
              </section>

              <section class="section-card">
                <div class="section-header"><div><h2 class="section-title">Recent jobs</h2><p class="section-copy">Newest durable work across all projects and repositories.</p></div></div>
                <%= if snapshot.jobs == [] do %>
                  <p class="empty-state">No jobs have been enqueued.</p>
                <% else %>
                  <div class="table-wrap"><table class="data-table">
                    <thead><tr><th>Work item</th><th>Repository</th><th>Kind</th><th>Status</th><th>Status detail</th><th>Worker</th><th>Attempts</th><th>Next-turn message</th></tr></thead>
                    <tbody><tr :for={job <- snapshot.jobs}>
                      <td><%= work_item_label(job) %></td><td><%= job.repository.full_name %></td><td><%= job.kind %></td>
                      <td><%= job.status %></td><td class="muted"><div class="detail-stack"><span><%= bounded_job_detail(job) %></span><span :if={coordination_context_overflow(snapshot, job)} class="manual-warning">Bounded context omitted <%= coordination_context_overflow(snapshot, job).omittedCount %> earlier message(s); durable history is preserved.</span></div></td><td><%= worker_name(job) %></td>
                      <td class="numeric"><%= job.attempt_count %> / <%= job.max_attempts %></td>
                      <td>
                        <.operator_coordination_form
                          :if={job.kind == :agent}
                          job={job}
                          csrf_token={@csrf_token}
                        />
                        <span :if={job.kind != :agent} class="muted">Unavailable for protected job kinds.</span>
                      </td>
                    </tr></tbody>
                  </table></div>
                <% end %>
              </section>

              <p class="muted mono">Snapshot <%= format_time(snapshot.generated_at) %>; reload the page to refresh.</p>
          <% end %>
        </main>
      </body>
    </html>
    """
  end

  attr(:label, :string, required: true)
  attr(:value, :integer, required: true)
  attr(:detail, :string, required: true)

  defp metric(assigns) do
    ~H"""
    <article class="metric-card"><p class="metric-label"><%= @label %></p><p class="metric-value numeric"><%= @value %></p><p class="metric-detail"><%= @detail %></p></article>
    """
  end

  attr(:approval, :map, required: true)
  attr(:decision, :string, required: true)
  attr(:label, :string, required: true)
  attr(:csrf_token, :string, required: true)

  defp approval_form(assigns) do
    ~H"""
    <form method="post" action={"/control-plane/approvals/#{@approval.id}/#{@decision}"}>
      <input type="hidden" name="_csrf_token" value={@csrf_token} />
      <label :if={@decision == "approved"} class="muted">
        <input type="checkbox" name="confirm_exact_input" value="yes" required /> I verified this repository, target, and exact digest.
      </label>
      <button type="submit" class="subtle-button"><%= @label %></button>
    </form>
    """
  end

  attr(:job, :map, required: true)
  attr(:csrf_token, :string, required: true)

  defp reserve_form(assigns) do
    ~H"""
    <form method="post" action={"/control-plane/manual/jobs/#{@job.id}/reserve"}>
      <input type="hidden" name="_csrf_token" value={@csrf_token} />
      <button type="submit" class="subtle-button">Reserve for this session</button>
    </form>
    """
  end

  attr(:job, :map, required: true)
  attr(:csrf_token, :string, required: true)

  defp operator_coordination_form(assigns) do
    assigns = assign(assigns, :client_message_id, Ecto.UUID.generate())

    ~H"""
    <form method="post" action={"/control-plane/jobs/#{@job.id}/messages"} class="coordination-message-form">
      <input type="hidden" name="_csrf_token" value={@csrf_token} />
      <input type="hidden" name="message[client_message_id]" value={@client_message_id} />
      <label>
        <span class="muted">Untrusted context for the next turn</span>
        <textarea name="message[body]" maxlength="4000" rows="3" required></textarea>
      </label>
      <button type="submit" class="subtle-button">Queue message</button>
    </form>
    """
  end

  attr(:message, :map, required: true)
  attr(:csrf_token, :string, required: true)

  defp operator_message_ack_form(assigns) do
    ~H"""
    <form method="post" action={"/control-plane/messages/#{@message.id}/acknowledge"} class="message-ack-form">
      <input type="hidden" name="_csrf_token" value={@csrf_token} />
      <button type="submit" class="subtle-button">Acknowledge</button>
    </form>
    """
  end

  attr(:worker, :map, required: true)
  attr(:csrf_token, :string, required: true)

  defp worker_action(assigns) do
    assigns = assign(assigns, :action, worker_action_name(assigns.worker))

    ~H"""
    <%= case @action do %>
      <% nil -> %>
        <span class="muted"><%= worker_action_unavailable_reason(@worker) %></span>
      <% action -> %>
        <form method="post" action={"/control-plane/workers/#{@worker.id}/draining"} class="worker-action-form">
          <input type="hidden" name="_csrf_token" value={@csrf_token} />
          <input type="hidden" name="state" value={action} />
          <label class="muted">
            <input type="checkbox" name="confirm_worker_action" value="yes" required />
            <%= worker_action_confirmation(action) %>
          </label>
          <button type="submit" class="subtle-button"><%= String.capitalize(action) %></button>
        </form>
    <% end %>
    """
  end

  attr(:reservation, :map, required: true)
  attr(:handoff_package, :any, required: true)
  attr(:generated_at, DateTime, required: true)
  attr(:csrf_token, :string, required: true)

  defp active_reservation(assigns) do
    adoption_required = reservation_expired?(assigns.reservation, assigns.generated_at)

    assigns =
      assigns
      |> assign(:adoption_required, adoption_required)
      |> assign(:resume_action, persisted_release_action(assigns.reservation))
      |> assign(:handoff_action, if(adoption_required, do: "adopt", else: "handoff"))
      |> assign(
        :handoff_label,
        if(adoption_required, do: "Adopt expired handoff and reconcile", else: "Reconcile handoff")
      )

    ~H"""
    <article class="manual-card">
      <div class="manual-card-header">
        <div>
          <p class="eyebrow">Attempt <%= @reservation.attempt_number %> · <%= work_item_label(@reservation.job) %></p>
          <h3 class="manual-card-title"><%= @reservation.repository_full_name %></h3>
        </div>
        <span class={state_badge_class(@reservation.status)}><%= @reservation.status %></span>
      </div>

      <dl class="reservation-meta">
        <div><dt>Operator</dt><dd><%= @reservation.operator %></dd></div>
        <div><dt>Assigned branch</dt><dd class="mono"><%= @reservation.branch %></dd></div>
        <div><dt>Base branch</dt><dd class="mono"><%= @reservation.base_branch %></dd></div>
        <div><dt>Trusted base SHA</dt><dd class="mono"><%= @reservation.base_sha %></dd></div>
        <div><dt>Expires</dt><dd class="mono"><%= format_time(@reservation.expires_at) %></dd></div>
        <div><dt>Reservation ID</dt><dd class="mono"><%= @reservation.id %></dd></div>
      </dl>

      <p :if={@reservation.last_error_code} class="manual-warning">
        Reconciliation state: <span class="mono"><%= @reservation.last_error_code %></span>
      </p>
      <p :if={@adoption_required} class="manual-warning">
        This reservation elapsed and remains fenced. Adoption requires the exact bounded handoff and immediately re-verifies GitHub.
      </p>

      <.codex_handoff_package result={@handoff_package} />

      <.handoff_form
        :if={handoff_form_available?(@reservation.status)}
        reservation={@reservation}
        action={@handoff_action}
        label={@handoff_label}
        csrf_token={@csrf_token}
      />

      <div :if={safe_finish_available?(@reservation.status)} class="safe-finish-grid">
        <.safe_finish_form reservation={@reservation} action="release" csrf_token={@csrf_token} />
        <.safe_finish_form reservation={@reservation} action="cancel" csrf_token={@csrf_token} />
      </div>

      <div :if={@resume_action} class="safe-finish-grid">
        <div>
          <p class="manual-warning">
            A prior safe-finish verification was interrupted. Resume only the persisted action; GitHub will be checked again before any job state changes.
          </p>
          <.safe_finish_form
            reservation={@reservation}
            action={@resume_action}
            csrf_token={@csrf_token}
            resume
          />
        </div>
      </div>

      <p :if={@reservation.status == :reconciling} class="muted">
        Handoff reconciliation is persisted. Resubmit only the exact same handoff to resume its fail-closed GitHub checks.
      </p>
    </article>
    """
  end

  attr(:result, :any, required: true)

  defp codex_handoff_package(assigns) do
    ~H"""
    <details class="handoff-package">
      <summary>Codex App handoff package</summary>
      <%= case @result do %>
        <% {:ok, %{data: data, pretty_json: pretty_json}} -> %>
          <p class="field-help">
            Copy this server-derived package into the manual Codex App session. It contains the immutable assignment and worker-visible context from direct prerequisites.
          </p>
          <p :if={handoff_context_value(data, "truncated", false)} class="manual-warning">
            Bounded context selected <%= handoff_context_value(data, "selectedCount", 0) %> of <%= handoff_context_value(data, "candidateCount", 0) %> durable message(s) and omitted <%= handoff_context_value(data, "omittedCount", 0) %> earlier message(s). The omitted history remains durable.
          </p>
          <pre class="code-panel"><%= pretty_json %></pre>
        <% {:error, reason} -> %>
          <p class="manual-warning"><%= handoff_package_error(reason) %></p>
      <% end %>
    </details>
    """
  end

  attr(:reservation, :map, required: true)
  attr(:action, :string, required: true)
  attr(:label, :string, required: true)
  attr(:csrf_token, :string, required: true)

  defp handoff_form(assigns) do
    ~H"""
    <form
      method="post"
      action={"/control-plane/manual/reservations/#{@reservation.id}/#{@action}"}
      class="handoff-form"
    >
      <input type="hidden" name="_csrf_token" value={@csrf_token} />
      <div class="form-field form-field-wide">
        <label for={"summary-#{@reservation.id}-#{@action}"}>Summary</label>
        <textarea
          id={"summary-#{@reservation.id}-#{@action}"}
          name="handoff[summary]"
          maxlength="4000"
          rows="4"
          required
        ></textarea>
      </div>
      <div class="form-field">
        <label for={"commit-#{@reservation.id}-#{@action}"}>Exact pushed commit SHA</label>
        <input
          id={"commit-#{@reservation.id}-#{@action}"}
          name="handoff[commit]"
          type="text"
          minlength="40"
          maxlength="64"
          inputmode="text"
          autocomplete="off"
          required
        />
      </div>
      <div class="form-field">
        <label for={"pr-#{@reservation.id}-#{@action}"}>Existing draft PR number (optional)</label>
        <input
          id={"pr-#{@reservation.id}-#{@action}"}
          name="handoff[pull_request_number]"
          type="number"
          min="1"
          step="1"
          inputmode="numeric"
        />
      </div>
      <div class="form-field">
        <label for={"tests-#{@reservation.id}-#{@action}"}>Tests, one per line</label>
        <textarea
          id={"tests-#{@reservation.id}-#{@action}"}
          name="handoff[tests]"
          maxlength="50050"
          rows="4"
        ></textarea>
      </div>
      <div class="form-field">
        <label for={"decisions-#{@reservation.id}-#{@action}"}>Decisions, one per line</label>
        <textarea
          id={"decisions-#{@reservation.id}-#{@action}"}
          name="handoff[decisions]"
          maxlength="20020"
          rows="4"
        ></textarea>
      </div>
      <div class="form-field">
        <label for={"blockers-#{@reservation.id}-#{@action}"}>Blockers, one per line</label>
        <textarea
          id={"blockers-#{@reservation.id}-#{@action}"}
          name="handoff[blockers]"
          maxlength="20020"
          rows="4"
        ></textarea>
      </div>
      <div class="form-field">
        <label for={"artifacts-#{@reservation.id}-#{@action}"}>Artifacts, one <span class="mono">label :: reference</span> per line</label>
        <textarea
          id={"artifacts-#{@reservation.id}-#{@action}"}
          name="handoff[artifacts]"
          maxlength="20100"
          rows="4"
          placeholder="iOS build :: DerivedData/Build/Products/Debug-iphonesimulator/RoutePlanner.app"
        ></textarea>
        <span class="field-help">References must be paths or identifiers, not URLs or credential material.</span>
      </div>
      <div class="form-field-wide">
        <button type="submit"><%= @label %></button>
      </div>
    </form>
    """
  end

  attr(:reservation, :map, required: true)
  attr(:action, :string, required: true)
  attr(:csrf_token, :string, required: true)
  attr(:resume, :boolean, default: false)

  defp safe_finish_form(assigns) do
    ~H"""
    <form
      method="post"
      action={"/control-plane/manual/reservations/#{@reservation.id}/#{@action}"}
      class="safe-finish-form"
    >
      <input type="hidden" name="_csrf_token" value={@csrf_token} />
      <label>
        <input type="checkbox" name="confirm_session_stopped" value="yes" required />
        I stopped the manual Codex session and understand GitHub must prove no branch changes.
      </label>
      <button type="submit" class={if(@action == "cancel", do: "danger-button", else: "subtle-button")}>
        <%= safe_finish_label(@action, @resume) %>
      </button>
    </form>
    """
  end

  attr(:reservation, :map, required: true)

  defp reservation_history_card(assigns) do
    assigns =
      assigns
      |> assign(:handoff, assigns.reservation.handoff || %{})
      |> assign(:pull_request_url, verified_pull_request_url(assigns.reservation))

    ~H"""
    <article class="manual-card manual-card-history">
      <div class="manual-card-header">
        <div>
          <p class="eyebrow">Attempt <%= @reservation.attempt_number %> · <%= work_item_label(@reservation.job) %></p>
          <h3 class="manual-card-title"><%= @reservation.repository_full_name %></h3>
        </div>
        <span class={state_badge_class(@reservation.status)}><%= @reservation.status %></span>
      </div>
      <dl class="reservation-meta">
        <div><dt>Operator</dt><dd><%= @reservation.operator %></dd></div>
        <div><dt>Branch</dt><dd class="mono"><%= @reservation.branch %></dd></div>
        <div><dt>Trusted base SHA</dt><dd class="mono"><%= @reservation.base_sha %></dd></div>
        <div><dt>Submitted commit</dt><dd class="mono"><%= @reservation.submitted_commit_sha || "n/a" %></dd></div>
        <div><dt>Finished</dt><dd class="mono"><%= terminal_time(@reservation) %></dd></div>
        <div><dt>Message</dt><dd class="mono"><%= message_id(@reservation) %></dd></div>
      </dl>

      <div :if={map_size(@handoff) > 0} class="handoff-details">
        <h4>Bounded handoff</h4>
        <p><%= Map.get(@handoff, "summary", "No summary stored") %></p>
        <.handoff_values label="Tests" values={Map.get(@handoff, "tests", [])} />
        <.handoff_values label="Decisions" values={Map.get(@handoff, "decisions", [])} />
        <.handoff_values label="Blockers" values={Map.get(@handoff, "blockers", [])} />
        <.artifact_values artifacts={Map.get(@handoff, "artifacts", [])} />
      </div>

      <p :if={@pull_request_url}>
        Draft pull request:
        <a href={@pull_request_url} target="_blank" rel="noreferrer" class="issue-id-link">
          #<%= @reservation.pull_request_number %>
        </a>
      </p>
    </article>
    """
  end

  attr(:label, :string, required: true)
  attr(:values, :list, required: true)

  defp handoff_values(assigns) do
    ~H"""
    <div :if={@values != []} class="handoff-list">
      <strong><%= @label %></strong>
      <ul><li :for={value <- @values}><%= value %></li></ul>
    </div>
    """
  end

  attr(:artifacts, :list, required: true)

  defp artifact_values(assigns) do
    ~H"""
    <div :if={@artifacts != []} class="handoff-list">
      <strong>Artifacts</strong>
      <ul>
        <li :for={artifact <- @artifacts}>
          <%= Map.get(artifact, "label", "artifact") %>: <span class="mono"><%= Map.get(artifact, "reference", "n/a") %></span>
        </li>
      </ul>
    </div>
    """
  end

  defp flash_message(flash, level) when is_map(flash) do
    Map.get(flash, level) || Map.get(flash, Atom.to_string(level))
  end

  defp flash_message(_flash, _level), do: nil

  defp handoff_package_error(:secret_material),
    do: "Handoff package blocked because stored task context appears to contain credential material."

  defp handoff_package_error(:handoff_package_too_large),
    do: "Handoff package blocked because the stored task context exceeds the safe display limit."

  defp handoff_package_error(_reason),
    do: "Handoff package is unavailable because its stored context failed validation."

  defp manual_job_branch(%{payload: payload}) do
    case map_value(payload, ["branch"]) do
      value when is_binary(value) -> bounded_display(value, 206)
      _value -> "Invalid immutable payload"
    end
  end

  defp manual_job_branch(_job), do: "Invalid immutable payload"

  defp manual_job_base_sha(%{payload: payload}) do
    case map_value(payload, ["baseSha"]) do
      value when is_binary(value) -> bounded_display(value, 64)
      _value -> "Invalid immutable payload"
    end
  end

  defp manual_job_base_sha(_job), do: "Invalid immutable payload"

  defp reservation_expired?(%{status: :expired}, _generated_at), do: true

  defp reservation_expired?(%{expires_at: %DateTime{} = expires_at}, %DateTime{} = generated_at),
    do: DateTime.compare(expires_at, generated_at) in [:lt, :eq]

  defp reservation_expired?(_reservation, _generated_at), do: true

  defp handoff_form_available?(status),
    do: status in [:active, :reconciling, :reconciliation_required, :expired]

  defp safe_finish_available?(status),
    do: status in [:active, :reconciliation_required, :expired]

  defp persisted_release_action(%{status: :release_verifying, release_action: :release}),
    do: "release"

  defp persisted_release_action(%{status: :release_verifying, release_action: :cancel}),
    do: "cancel"

  defp persisted_release_action(_reservation), do: nil

  defp safe_finish_label("release", true), do: "Resume release verification"
  defp safe_finish_label("cancel", true), do: "Resume cancel verification"
  defp safe_finish_label("release", false), do: "Release to worker queue"
  defp safe_finish_label("cancel", false), do: "Cancel job safely"

  defp verified_pull_request_url(%{
         repository_full_name: repository,
         pull_request_number: number,
         pull_request_url: url
       })
       when is_binary(repository) and is_integer(number) and number > 0 and is_binary(url) do
    expected = "https://github.com/#{repository}/pull/#{number}"
    if String.downcase(url) == String.downcase(expected), do: url, else: nil
  end

  defp verified_pull_request_url(_reservation), do: nil

  defp terminal_time(%{completed_at: %DateTime{} = time}), do: format_time(time)
  defp terminal_time(%{released_at: %DateTime{} = time}), do: format_time(time)
  defp terminal_time(%{canceled_at: %DateTime{} = time}), do: format_time(time)
  defp terminal_time(_reservation), do: "n/a"

  defp message_id(%{message: %{id: id}}) when is_binary(id), do: id
  defp message_id(_reservation), do: "n/a"

  defp bounded_display(value, maximum_bytes) do
    value = String.replace(value, ~r/[\x00-\x1f\x7f]/u, " ")

    if byte_size(value) <= maximum_bytes,
      do: value,
      else: String.slice(value, 0, maximum_bytes)
  end

  defp bounded_message_body(value) when is_binary(value), do: bounded_display(value, 2_000)
  defp bounded_message_body(_value), do: "Invalid message body"

  defp work_item_label(%{work_item: %{identifier: identifier, title: title}}), do: "#{identifier}: #{title}"
  defp work_item_label(_job), do: "Unknown work item"

  defp worker_name(%{assigned_worker: %{name: name}}), do: name
  defp worker_name(_job), do: "Unassigned"

  defp coordination_context_overflow(snapshot, job) do
    snapshot
    |> Map.get(:coordination_context_overflows, %{})
    |> Map.get(job.id)
  end

  defp worker_policy_state(%{revoked_at: %DateTime{}}), do: :canceled
  defp worker_policy_state(%{draining: true}), do: :draining
  defp worker_policy_state(_worker), do: :active

  defp worker_policy_label(%{revoked_at: %DateTime{}}), do: "revoked"
  defp worker_policy_label(%{draining: true}), do: "draining"
  defp worker_policy_label(_worker), do: "accepting claims"

  defp worker_repository_scope_summary(%{repository_scopes: scopes}) when is_list(scopes) do
    names =
      scopes
      |> Enum.map(&worker_repository_scope_name/1)
      |> Enum.reject(&is_nil/1)
      |> Enum.sort()

    unavailable_count = length(scopes) - length(names)
    visible_names = Enum.take(names, @worker_repository_scope_display_limit)
    omitted_count = length(names) - length(visible_names)

    visible_names
    |> append_scope_count(omitted_count, "more")
    |> append_scope_count(unavailable_count, "unavailable")
    |> case do
      [] -> "No repositories assigned"
      values -> Enum.join(values, ", ")
    end
  end

  defp worker_repository_scope_summary(_worker), do: "Unavailable in this snapshot"

  defp worker_repository_scope_name(%{repository: %{full_name: full_name}})
       when is_binary(full_name) do
    full_name
    |> String.replace(~r/[\x00-\x1f\x7f]/u, " ")
    |> String.slice(0, @worker_repository_scope_name_limit)
  end

  defp worker_repository_scope_name(_scope), do: nil

  defp append_scope_count(values, 0, _label), do: values
  defp append_scope_count(values, count, label), do: values ++ ["+#{count} #{label}"]

  defp worker_credential_generation(%{
         credential_generation: generation,
         registered_credential_generation: nil
       }),
       do: "pending / #{generation}"

  defp worker_credential_generation(%{
         credential_generation: generation,
         registered_credential_generation: registered_generation
       }),
       do: "#{registered_generation} / #{generation}"

  defp worker_action_name(%{revoked_at: %DateTime{}}), do: nil
  defp worker_action_name(%{draining: false}), do: "drain"

  defp worker_action_name(%{
         draining: true,
         status: :online,
         credential_generation: generation,
         registered_credential_generation: generation
       }),
       do: "resume"

  defp worker_action_name(_worker), do: nil

  defp worker_action_unavailable_reason(%{revoked_at: %DateTime{}}),
    do: "Revoked; rotate with the owner-approved task."

  defp worker_action_unavailable_reason(%{
         credential_generation: generation,
         registered_credential_generation: registered_generation
       })
       when generation != registered_generation,
       do: "Awaiting current credential registration."

  defp worker_action_unavailable_reason(%{status: status}) when status != :online,
    do: "Start and register this worker before resume."

  defp worker_action_unavailable_reason(_worker), do: "No action is currently available."

  defp worker_action_confirmation("drain"), do: "Stop new claims for this worker."
  defp worker_action_confirmation("resume"), do: "Allow new claims for this worker."

  defp short_sha(sha) when is_binary(sha), do: String.slice(sha, 0, 12)
  defp short_sha(_sha), do: "n/a"

  defp approval_target_details(approval) do
    payload = approval.job.payload || %{}

    [
      "job=#{approval.job.kind}",
      detail("branch", map_value(payload, ["branch", "target_branch"])),
      detail("base", approval_base_sha(payload)),
      detail("target", map_value(payload, ["target", "environment", "operation"])),
      detail("artifact", map_value(payload, ["artifact_digest", "artifact", "release"]))
    ]
    |> Enum.reject(&is_nil/1)
  end

  defp approval_base_sha(payload) do
    map_value(payload, ["baseSha", "base_sha"]) ||
      payload
      |> Map.get("repository", %{})
      |> map_value(["baseSha", "base_sha"])
  end

  defp map_value(map, keys) when is_map(map) do
    Enum.find_value(keys, fn key -> Map.get(map, key) end)
  end

  defp map_value(_map, _keys), do: nil

  defp handoff_context_value(%{"coordinationContext" => context}, key, default)
       when is_map(context),
       do: Map.get(context, key, default)

  defp handoff_context_value(_data, _key, default), do: default

  defp detail(_label, nil), do: nil

  defp detail(label, value) when is_binary(value) do
    sanitized = value |> String.replace(~r/[\x00-\x1f\x7f]/u, " ") |> String.slice(0, 160)
    if sanitized == "", do: nil, else: "#{label}=#{sanitized}"
  end

  defp detail(_label, _value), do: nil

  defp pull_request_state(%{state: state}) when state in [:merged, :closed], do: Atom.to_string(state)
  defp pull_request_state(%{state: state, draft: true}), do: "#{state} draft"
  defp pull_request_state(%{state: state, draft: false}), do: "#{state} ready"

  defp state_badge_class(state)
       when state in [:success, :approved, :open, :active, :completed, :released],
       do: "state-badge state-badge-active"

  defp state_badge_class(state) when state in [:failure, :changes_requested, :canceled],
    do: "state-badge state-badge-danger"

  defp state_badge_class(_state), do: "state-badge state-badge-warning"

  defp bounded_job_detail(%{last_error: value}) when is_binary(value) do
    value
    |> String.replace(~r/[\x00-\x1f\x7f]/u, " ")
    |> String.slice(0, 240)
  end

  defp bounded_job_detail(_job), do: "—"

  defp format_time(%DateTime{} = time), do: DateTime.to_iso8601(time)
  defp format_time(_time), do: "n/a"
end
