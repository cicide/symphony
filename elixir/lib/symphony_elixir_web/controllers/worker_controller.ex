defmodule SymphonyElixirWeb.WorkerController do
  @moduledoc """
  Authenticated HTTP boundary for version 1 native workers.

  Worker identity and the credential generation observed during authentication
  always come from `WorkerAuth`. Authoritative transactions revalidate that
  generation and run mutations additionally require the current lease token and
  fencing token, so a stale or spoofed worker cannot mutate a newer attempt.
  """

  use Phoenix.Controller, formats: [:json]

  alias Ecto.Changeset
  alias Plug.Conn
  alias SymphonyElixir.ControlPlane
  alias SymphonyElixir.GitHubApp.CredentialBroker
  alias SymphonyElixirWeb.WorkerProtocol

  @heartbeat_interval_seconds 15
  @lease_duration_seconds 60
  @renew_after_seconds 20
  @terminal_claim_projection_errors [
    :invalid_coordination_context,
    :secret_material,
    :coordination_message_too_large
  ]

  @spec registration(Conn.t(), map()) :: Conn.t()
  def registration(conn, params) do
    %{worker_id: worker_id, credential_generation: credential_generation} =
      conn.assigns.worker_auth

    with {:ok, attrs} <- WorkerProtocol.registration(params),
         {:ok, _registered_worker} <-
           ControlPlane.update_worker_registration(worker_id, credential_generation, attrs) do
      json(conn, %{
        workerId: worker_id,
        heartbeatIntervalSeconds: @heartbeat_interval_seconds,
        leaseDurationSeconds: @lease_duration_seconds
      })
    else
      {:error, {:invalid_request, field}} -> invalid_request(conn, field)
      {:error, reason} -> control_plane_error(conn, reason)
    end
  end

  @spec heartbeat(Conn.t(), map()) :: Conn.t()
  def heartbeat(conn, params) do
    %{worker_id: worker_id, credential_generation: credential_generation} =
      conn.assigns.worker_auth

    with {:ok, _active_run_ids} <- WorkerProtocol.heartbeat(params),
         {:ok, _updated_worker} <-
           ControlPlane.heartbeat_worker(worker_id, credential_generation) do
      send_resp(conn, :no_content, "")
    else
      {:error, {:invalid_request, field}} -> invalid_request(conn, field)
      {:error, reason} -> control_plane_error(conn, reason)
    end
  end

  @spec claim(Conn.t(), map()) :: Conn.t()
  def claim(conn, params) do
    %{worker_id: worker_id, credential_generation: credential_generation} =
      conn.assigns.worker_auth

    with :ok <- WorkerProtocol.claim(params),
         {:ok, claimed} <-
           ControlPlane.claim_next_job(
             worker_id,
             credential_generation,
             "worker:#{worker_id}",
             lease_seconds: @lease_duration_seconds
           ) do
      respond_with_claim(conn, worker_id, credential_generation, claimed)
    else
      {:error, reason}
      when reason in [:no_job_available, :worker_at_capacity, :worker_draining] ->
        send_resp(conn, :no_content, "")

      {:error, {:invalid_request, field}} ->
        invalid_request(conn, field)

      {:error, reason} ->
        control_plane_error(conn, reason)
    end
  end

  @spec run_heartbeat(Conn.t(), map()) :: Conn.t()
  def run_heartbeat(conn, params) do
    %{worker_id: worker_id, credential_generation: credential_generation} =
      conn.assigns.worker_auth

    with {:ok, run_id} <- WorkerProtocol.run_id(params["run_id"]),
         {:ok, credentials} <- WorkerProtocol.lease_credentials(params),
         {:ok, job} <-
           ControlPlane.renew_run_lease(
             run_id,
             worker_id,
             credential_generation,
             credentials.lease_token,
             credentials.fencing_token,
             lease_seconds: @lease_duration_seconds
           ) do
      json(conn, lease_timing(job.lease_expires_at))
    else
      {:error, {:invalid_request, field}} -> invalid_request(conn, field)
      {:error, reason} -> control_plane_error(conn, reason)
    end
  end

  @spec run_event(Conn.t(), map()) :: Conn.t()
  def run_event(conn, params) do
    %{worker_id: worker_id, credential_generation: credential_generation} =
      conn.assigns.worker_auth

    with {:ok, run_id} <- WorkerProtocol.run_id(params["run_id"]),
         {:ok, credentials} <- WorkerProtocol.lease_credentials(params),
         {:ok, event} <- WorkerProtocol.event(params),
         {:ok, _stored_event} <-
           ControlPlane.append_worker_run_event(
             run_id,
             worker_id,
             credential_generation,
             credentials.lease_token,
             credentials.fencing_token,
             event
           ) do
      send_resp(conn, :no_content, "")
    else
      {:error, {:invalid_request, field}} -> invalid_request(conn, field)
      {:error, reason} -> control_plane_error(conn, reason)
    end
  end

  @spec coordination_messages(Conn.t(), map()) :: Conn.t()
  def coordination_messages(conn, params) do
    %{worker_id: worker_id, credential_generation: credential_generation} =
      conn.assigns.worker_auth

    with {:ok, run_id} <- WorkerProtocol.run_id(params["run_id"]),
         {:ok, credentials} <- WorkerProtocol.coordination_message_query(params),
         {:ok, page} <-
           ControlPlane.list_coordination_messages(
             run_id,
             worker_id,
             credential_generation,
             credentials.lease_token,
             credentials.fencing_token,
             after_message_id: credentials.after_message_id
           ),
         {:ok, projected} <- WorkerProtocol.coordination_messages(page.messages) do
      conn
      |> put_resp_header("cache-control", "no-store")
      |> put_resp_header("pragma", "no-cache")
      |> json(%{
        messages: projected,
        nextAfterMessageId: page.next_after_message_id,
        coordinationContext: page.context
      })
    else
      {:error, {:invalid_request, field}} -> invalid_request(conn, field)
      {:error, reason} -> control_plane_error(conn, reason)
    end
  end

  @spec create_coordination_message(Conn.t(), map()) :: Conn.t()
  def create_coordination_message(conn, params) do
    %{worker_id: worker_id, credential_generation: credential_generation} =
      conn.assigns.worker_auth

    with {:ok, run_id} <- WorkerProtocol.run_id(params["run_id"]),
         {:ok, message} <- WorkerProtocol.coordination_message(params),
         {:ok, persisted} <-
           ControlPlane.append_worker_coordination_message(
             run_id,
             worker_id,
             credential_generation,
             message.lease_token,
             message.fencing_token,
             message
           ) do
      conn
      |> put_resp_header("cache-control", "no-store")
      |> put_resp_header("pragma", "no-cache")
      |> put_status(:created)
      |> json(%{messageId: persisted.id})
    else
      {:error, {:invalid_request, field}} -> invalid_request(conn, field)
      {:error, reason} -> control_plane_error(conn, reason)
    end
  end

  @spec acknowledge_coordination_messages(Conn.t(), map()) :: Conn.t()
  def acknowledge_coordination_messages(conn, params) do
    %{worker_id: worker_id, credential_generation: credential_generation} =
      conn.assigns.worker_auth

    with {:ok, run_id} <- WorkerProtocol.run_id(params["run_id"]),
         {:ok, acknowledgement} <-
           WorkerProtocol.coordination_message_acknowledgement(params),
         {:ok, _count} <-
           ControlPlane.acknowledge_coordination_messages(
             run_id,
             worker_id,
             credential_generation,
             acknowledgement.lease_token,
             acknowledgement.fencing_token,
             acknowledgement.message_ids
           ) do
      send_resp(conn, :no_content, "")
    else
      {:error, {:invalid_request, field}} -> invalid_request(conn, field)
      {:error, reason} -> control_plane_error(conn, reason)
    end
  end

  @spec repository_credentials(Conn.t(), map()) :: Conn.t()
  def repository_credentials(conn, params) do
    %{worker_id: worker_id, credential_generation: credential_generation} =
      conn.assigns.worker_auth

    with {:ok, run_id} <- WorkerProtocol.run_id(params["run_id"]),
         {:ok, request} <- WorkerProtocol.repository_credential_request(params),
         {:ok, credential} <-
           credential_issuer().issue(
             run_id,
             worker_id,
             credential_generation,
             request.lease_token,
             request.fencing_token,
             request.purpose
           ) do
      conn
      |> put_resp_header("cache-control", "no-store")
      |> put_resp_header("pragma", "no-cache")
      |> json(%{
        username: credential.username,
        password: credential.password,
        expiresAt: credential.expires_at
      })
    else
      {:error, {:invalid_request, field}} -> invalid_request(conn, field)
      {:error, reason} -> control_plane_error(conn, reason)
    end
  end

  @spec complete(Conn.t(), map()) :: Conn.t()
  def complete(conn, params) do
    %{worker_id: worker_id, credential_generation: credential_generation} =
      conn.assigns.worker_auth

    with {:ok, run_id} <- WorkerProtocol.run_id(params["run_id"]),
         {:ok, credentials} <- WorkerProtocol.lease_credentials(params),
         {:ok, outcome, completion_attrs} <- WorkerProtocol.completion(params),
         {:ok, _completed} <-
           ControlPlane.finish_run(
             run_id,
             worker_id,
             credential_generation,
             credentials.lease_token,
             credentials.fencing_token,
             outcome,
             completion_attrs
           ) do
      send_resp(conn, :no_content, "")
    else
      {:error, {:invalid_request, field}} -> invalid_request(conn, field)
      {:error, reason} -> control_plane_error(conn, reason)
    end
  end

  defp respond_with_claim(conn, worker_id, credential_generation, claimed) do
    with {:ok, page} <-
           ControlPlane.list_coordination_messages(
             claimed.run.id,
             worker_id,
             credential_generation,
             claimed.lease_token,
             claimed.fencing_token
           ),
         {:ok, assignment} <- WorkerProtocol.assignment(claimed, page.messages) do
      assignment = Map.put(assignment, :coordinationContext, page.context)

      assignment =
        if page.next_after_message_id do
          Map.put(
            assignment,
            :coordinationNextAfterMessageId,
            page.next_after_message_id
          )
        else
          assignment
        end

      response = %{
        runId: claimed.run.id,
        leaseToken: claimed.lease_token,
        fencingToken: claimed.fencing_token,
        leaseExpiresAt: DateTime.to_iso8601(claimed.job.lease_expires_at),
        leaseDurationMs: @lease_duration_seconds * 1_000,
        renewAfterMs: @renew_after_seconds * 1_000,
        job: assignment
      }

      case WorkerProtocol.validate_claim_response(response) do
        :ok ->
          conn
          |> put_resp_header("cache-control", "no-store")
          |> put_resp_header("pragma", "no-cache")
          |> json(response)

        {:error, {:invalid_request, field}} ->
          reject_invalid_claim(claimed, worker_id, credential_generation)
          invalid_request(conn, field)
      end
    else
      {:error, {:invalid_request, field}} ->
        reject_invalid_claim(claimed, worker_id, credential_generation)
        invalid_request(conn, field)

      {:error, reason} when reason in @terminal_claim_projection_errors ->
        reject_invalid_claim(claimed, worker_id, credential_generation)
        invalid_request(conn, "job assignment")

      {:error, reason} ->
        control_plane_error(conn, reason)
    end
  end

  defp reject_invalid_claim(claimed, worker_id, credential_generation) do
    ControlPlane.finish_run(
      claimed.run.id,
      worker_id,
      credential_generation,
      claimed.lease_token,
      claimed.fencing_token,
      :failed,
      %{
        actor: "coordinator",
        error: "invalid worker assignment",
        metadata: %{"failure_class" => "invalid_worker_assignment"}
      }
    )
  end

  defp lease_timing(lease_expires_at) do
    %{
      leaseExpiresAt: DateTime.to_iso8601(lease_expires_at),
      leaseDurationMs: @lease_duration_seconds * 1_000,
      renewAfterMs: @renew_after_seconds * 1_000
    }
  end

  defp invalid_request(conn, field) do
    json_error(conn, :unprocessable_entity, "invalid_request", "Invalid #{field}")
  end

  defp control_plane_error(conn, :lease_expired) do
    json_error(conn, :gone, "lease_expired", "Run lease has expired")
  end

  defp control_plane_error(conn, reason)
       when reason in [
              :lease_lost,
              :run_not_found,
              :job_not_found,
              :event_idempotency_conflict
            ] do
    json_error(conn, :conflict, "lease_lost", "Run lease is no longer current")
  end

  defp control_plane_error(conn, :message_idempotency_conflict) do
    json_error(
      conn,
      :conflict,
      "message_idempotency_conflict",
      "Message identifier was already used for different content"
    )
  end

  defp control_plane_error(conn, reason)
       when reason in [
              :invalid_coordination_cursor,
              :invalid_coordination_message_ids
            ] do
    invalid_request(conn, "coordination messages")
  end

  defp control_plane_error(conn, :worker_not_found) do
    json_error(conn, :unauthorized, "worker_not_found", "Authenticated worker no longer exists")
  end

  defp control_plane_error(conn, :worker_credential_stale) do
    conn
    |> put_resp_header("www-authenticate", "Bearer")
    |> json_error(
      :unauthorized,
      "worker_credential_stale",
      "Worker credential is no longer current"
    )
  end

  defp control_plane_error(conn, :worker_registration_required) do
    json_error(
      conn,
      :conflict,
      "worker_registration_required",
      "Worker must complete registration before becoming online"
    )
  end

  defp control_plane_error(conn, :worker_not_online) do
    json_error(conn, :conflict, "worker_not_online", "Worker must register before claiming work")
  end

  defp control_plane_error(conn, :worker_registration_mismatch) do
    json_error(
      conn,
      :conflict,
      "worker_registration_mismatch",
      "Worker registration does not match its operator-provisioned identity"
    )
  end

  defp control_plane_error(conn, :repository_credentials_not_allowed) do
    json_error(
      conn,
      :forbidden,
      "repository_credentials_not_allowed",
      "Run may not obtain repository credentials"
    )
  end

  defp control_plane_error(conn, :missing_completed_head_sha) do
    json_error(
      conn,
      :unprocessable_entity,
      "missing_completed_head_sha",
      "A successful branch job must report its exact head commit"
    )
  end

  defp control_plane_error(conn, {:repository_credential_rate_limited, retry_after_seconds})
       when is_integer(retry_after_seconds) and retry_after_seconds in 1..86_400 do
    conn
    |> put_resp_header("retry-after", Integer.to_string(retry_after_seconds))
    |> json_error(
      :too_many_requests,
      "repository_credential_rate_limited",
      "Repository credential request rate limit exceeded"
    )
  end

  defp control_plane_error(conn, {:repository_credential_configuration_error, code})
       when is_atom(code) do
    json_error(
      conn,
      :failed_dependency,
      "repository_credential_configuration_error",
      "Repository credential configuration requires operator attention"
    )
  end

  defp control_plane_error(conn, %Changeset{}) do
    json_error(
      conn,
      :unprocessable_entity,
      "invalid_request",
      "Request violates a control-plane constraint"
    )
  end

  defp control_plane_error(conn, _reason) do
    json_error(
      conn,
      :service_unavailable,
      "control_plane_unavailable",
      "Control plane could not process the request"
    )
  end

  defp json_error(conn, status, code, message) do
    conn
    |> put_status(status)
    |> json(%{error: %{code: code, message: message}})
  end

  defp credential_issuer do
    Application.get_env(:symphony_elixir, :github_credential_issuer, CredentialBroker)
  end
end
