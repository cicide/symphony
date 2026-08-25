defmodule SymphonyElixirWeb.ControlPlaneDashboardController do
  @moduledoc """
  Serves the owner-only control-plane dashboard and explicit operator actions.

  Manual coordination actions accept only record UUIDs and bounded handoff
  fields. Operator identity and the privileged GitHub App client always come
  from coordinator-owned authentication and configuration.
  """

  use Phoenix.Controller, formats: [:html]

  alias Phoenix.HTML.Safe
  alias SymphonyElixir.ControlPlane
  alias SymphonyElixir.ControlPlane.ManualCoordination
  alias SymphonyElixir.ControlPlane.SecretGuard
  alias SymphonyElixir.ControlPlane.Snapshot
  alias SymphonyElixir.Integrations
  alias SymphonyElixirWeb.ControlPlaneDashboardHTML

  @manual_service_config_key :manual_coordination_service
  @github_client_factory_config_key :manual_github_client_factory
  @allowed_handoff_fields MapSet.new([
                            "summary",
                            "tests",
                            "decisions",
                            "blockers",
                            "artifacts",
                            "commit",
                            "pull_request_number"
                          ])
  @maximum_summary_bytes 4_000
  @maximum_tests_text_bytes 50_050
  @maximum_decisions_text_bytes 20_020
  @maximum_blockers_text_bytes 20_020
  @maximum_artifacts_text_bytes 20_100
  @maximum_list_entry_bytes 1_000
  @maximum_artifact_field_bytes 500
  @maximum_tests 50
  @maximum_decisions 20
  @maximum_blockers 20
  @maximum_artifacts 20
  @maximum_raw_handoff_fields 8
  @maximum_operator_message_bytes 4_000

  @spec show(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def show(conn, _params) do
    case authenticated_operator(conn) do
      {:ok, operator} -> render_dashboard(conn, operator)
      {:error, reason} -> render_fixed_error(conn, reason)
    end
  end

  defp render_dashboard(conn, operator) do
    body =
      ControlPlaneDashboardHTML.index(%{
        result: Snapshot.load(operator),
        csrf_token: Plug.CSRFProtection.get_csrf_token(),
        flash: Map.get(conn.assigns, :flash, %{})
      })
      |> Safe.to_iodata()

    conn
    |> put_resp_header("cache-control", "no-store")
    |> html(body)
  end

  @spec decide_approval(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def decide_approval(conn, %{"approval_id" => approval_id, "decision" => decision} = params) do
    with {:ok, approval_id} <- approval_uuid_param(approval_id),
         {:ok, normalized_decision} <- normalize_decision(decision),
         :ok <- require_exact_input_confirmation(normalized_decision, params),
         {:ok, operator} <- authenticated_operator(conn),
         {:ok, _approval} <-
           ControlPlane.decide_approval(approval_id, normalized_decision, %{
             decided_by: operator
           }) do
      conn
      |> put_flash(:info, "Approval #{decision} recorded")
      |> redirect(to: "/control-plane")
    else
      {:error, :invalid_decision} ->
        conn
        |> put_status(:unprocessable_entity)
        |> html("Invalid approval decision")

      {:error, :confirmation_required} ->
        conn
        |> put_status(:unprocessable_entity)
        |> html("Exact approval input confirmation is required")

      {:error, reason} ->
        render_fixed_error(conn, reason)
    end
  end

  def decide_approval(conn, _params) do
    conn
    |> put_status(:bad_request)
    |> html("Invalid approval request")
  end

  @spec reserve_manual_job(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def reserve_manual_job(conn, params) do
    with {:ok, job_id} <- uuid_param(params, "job_id"),
         {:ok, operator} <- authenticated_operator(conn),
         {:ok, _reservation} <- manual_call(:reserve_job, [job_id, operator, []]) do
      redirect_with_notice(conn, :info, "Manual Codex job reserved for this operator.")
    else
      {:error, reason} -> render_fixed_error(conn, reason)
    end
  end

  @spec submit_manual_handoff(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def submit_manual_handoff(conn, params) do
    complete_manual_handoff(conn, params, :submit_handoff)
  end

  @spec adopt_manual_handoff(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def adopt_manual_handoff(conn, params) do
    complete_manual_handoff(conn, params, :adopt_expired_handoff)
  end

  @spec release_manual_reservation(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def release_manual_reservation(conn, params) do
    safely_finish_manual_reservation(conn, params, :release_reservation)
  end

  @spec cancel_manual_reservation(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def cancel_manual_reservation(conn, params) do
    safely_finish_manual_reservation(conn, params, :cancel_reservation)
  end

  @spec set_worker_draining(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def set_worker_draining(conn, params) do
    with {:ok, operator} <- authenticated_operator(conn),
         {:ok, worker_id} <- worker_uuid_param(params),
         {:ok, draining, action_label} <- normalize_worker_action(Map.get(params, "state")),
         :ok <- require_worker_action_confirmation(params),
         {:ok, _worker} <- ControlPlane.set_worker_draining(worker_id, draining, operator) do
      redirect_with_notice(conn, :info, "Worker #{action_label} recorded.")
    else
      {:error, reason} -> render_fixed_error(conn, reason)
    end
  end

  @spec post_coordination_message(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def post_coordination_message(conn, params) do
    with {:ok, operator} <- authenticated_operator(conn),
         {:ok, job_id} <- job_uuid_param(params),
         {:ok, client_message_id, body} <- operator_message_params(params),
         {:ok, _message} <-
           ControlPlane.create_operator_coordination_message(
             job_id,
             operator,
             client_message_id,
             body
           ) do
      redirect_with_notice(conn, :info, "Coordination message queued for the next Codex turn.")
    else
      {:error, reason} -> render_fixed_error(conn, reason)
    end
  end

  @spec acknowledge_operator_message(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def acknowledge_operator_message(conn, params) do
    with {:ok, operator} <- authenticated_operator(conn),
         {:ok, message_id} <- message_uuid_param(params),
         {:ok, _message} <- ControlPlane.acknowledge_operator_message(message_id, operator) do
      redirect_with_notice(conn, :info, "Operator message acknowledged.")
    else
      {:error, reason} -> render_fixed_error(conn, reason)
    end
  end

  defp normalize_decision("approved"), do: {:ok, :approved}
  defp normalize_decision("rejected"), do: {:ok, :rejected}
  defp normalize_decision(_decision), do: {:error, :invalid_decision}

  defp require_exact_input_confirmation(:approved, %{"confirm_exact_input" => "yes"}),
    do: :ok

  defp require_exact_input_confirmation(:approved, _params),
    do: {:error, :confirmation_required}

  defp require_exact_input_confirmation(:rejected, _params), do: :ok

  defp normalize_worker_action("drain"), do: {:ok, true, "drain"}
  defp normalize_worker_action("resume"), do: {:ok, false, "resume"}
  defp normalize_worker_action(_state), do: {:error, :invalid_worker_action}

  defp require_worker_action_confirmation(%{"confirm_worker_action" => "yes"}), do: :ok
  defp require_worker_action_confirmation(_params), do: {:error, :worker_action_confirmation_required}

  defp complete_manual_handoff(conn, params, operation) do
    with {:ok, reservation_id} <- uuid_param(params, "reservation_id"),
         {:ok, operator} <- authenticated_operator(conn),
         {:ok, handoff} <- handoff_params(params),
         {:ok, github_client} <- github_client(),
         {:ok, _result} <-
           manual_call(operation, [reservation_id, operator, handoff, github_client, []]) do
      redirect_with_notice(conn, :info, "Manual handoff reconciled as a draft pull request.")
    else
      {:error, reason} -> render_fixed_error(conn, reason)
    end
  end

  defp safely_finish_manual_reservation(conn, params, operation) do
    with {:ok, reservation_id} <- uuid_param(params, "reservation_id"),
         :ok <- require_stopped_session_confirmation(params),
         {:ok, operator} <- authenticated_operator(conn),
         {:ok, github_client} <- github_client(),
         {:ok, _result} <- manual_call(operation, [reservation_id, operator, github_client, []]) do
      message =
        if operation == :release_reservation,
          do: "Reservation safely released to the worker queue.",
          else: "Reservation and job safely canceled."

      redirect_with_notice(conn, :info, message)
    else
      {:error, reason} -> render_fixed_error(conn, reason)
    end
  end

  defp authenticated_operator(%Plug.Conn{
         assigns: %{operator_authenticated: true, operator_name: operator}
       })
       when is_binary(operator) and byte_size(operator) > 0,
       do: {:ok, operator}

  defp authenticated_operator(_conn), do: {:error, :operator_not_authenticated}

  defp uuid_param(params, key) when is_map(params) do
    case Map.get(params, key) do
      value when is_binary(value) ->
        case Ecto.UUID.cast(value) do
          {:ok, uuid} -> {:ok, uuid}
          :error -> {:error, :invalid_manual_identifier}
        end

      _value ->
        {:error, :invalid_manual_identifier}
    end
  end

  defp worker_uuid_param(params) do
    case uuid_param(params, "worker_id") do
      {:ok, worker_id} -> {:ok, worker_id}
      {:error, :invalid_manual_identifier} -> {:error, :invalid_worker_identifier}
    end
  end

  defp job_uuid_param(params) do
    case uuid_param(params, "job_id") do
      {:ok, job_id} -> {:ok, job_id}
      {:error, :invalid_manual_identifier} -> {:error, :invalid_job_identifier}
    end
  end

  defp message_uuid_param(params) do
    case uuid_param(params, "message_id") do
      {:ok, message_id} -> {:ok, message_id}
      {:error, :invalid_manual_identifier} -> {:error, :invalid_message_identifier}
    end
  end

  defp operator_message_params(%{"message" => fields}) when is_map(fields) and map_size(fields) == 2 do
    if Map.has_key?(fields, "body") and Map.has_key?(fields, "client_message_id") do
      with {:ok, client_message_id} <- cast_message_uuid(Map.get(fields, "client_message_id")),
           {:ok, body} <- bounded_operator_message(Map.get(fields, "body")) do
        {:ok, client_message_id, body}
      end
    else
      {:error, :invalid_coordination_message}
    end
  end

  defp operator_message_params(_params), do: {:error, :invalid_coordination_message}

  defp cast_message_uuid(value) when is_binary(value) do
    case Ecto.UUID.cast(value) do
      {:ok, id} -> {:ok, id}
      :error -> {:error, :invalid_message_identifier}
    end
  end

  defp cast_message_uuid(_value), do: {:error, :invalid_message_identifier}

  defp bounded_operator_message(value) when is_binary(value) do
    body = String.trim(value)

    cond do
      body == "" or not String.valid?(body) or String.contains?(body, <<0>>) ->
        {:error, :invalid_coordination_message}

      byte_size(body) > @maximum_operator_message_bytes ->
        {:error, :invalid_coordination_message}

      not is_nil(SecretGuard.secret_material_path(body)) ->
        {:error, :secret_material}

      true ->
        {:ok, body}
    end
  end

  defp bounded_operator_message(_value), do: {:error, :invalid_coordination_message}

  defp approval_uuid_param(value) do
    case Ecto.UUID.cast(value) do
      {:ok, approval_id} -> {:ok, approval_id}
      :error -> {:error, :invalid_approval_identifier}
    end
  end

  defp require_stopped_session_confirmation(%{"confirm_session_stopped" => "yes"}), do: :ok
  defp require_stopped_session_confirmation(_params), do: {:error, :stopped_session_confirmation_required}

  defp handoff_params(%{"handoff" => fields}) when is_map(fields) do
    with true <- raw_handoff_fields_bounded?(fields),
         nil <- SecretGuard.unsafe_path(fields),
         true <- allowed_handoff_fields?(fields),
         {:ok, summary} <- bounded_required_string(fields, "summary", @maximum_summary_bytes),
         {:ok, tests} <-
           bounded_lines(
             fields,
             "tests",
             @maximum_tests_text_bytes,
             @maximum_tests,
             @maximum_list_entry_bytes
           ),
         {:ok, decisions} <-
           bounded_lines(
             fields,
             "decisions",
             @maximum_decisions_text_bytes,
             @maximum_decisions,
             @maximum_list_entry_bytes
           ),
         {:ok, blockers} <-
           bounded_lines(
             fields,
             "blockers",
             @maximum_blockers_text_bytes,
             @maximum_blockers,
             @maximum_list_entry_bytes
           ),
         {:ok, artifacts} <- artifact_lines(fields),
         {:ok, commit} <- bounded_required_string(fields, "commit", 64),
         {:ok, pull_request_number} <- optional_positive_integer(fields, "pull_request_number") do
      {:ok,
       %{
         "summary" => summary,
         "tests" => tests,
         "decisions" => decisions,
         "blockers" => blockers,
         "artifacts" => artifacts,
         "commit" => commit,
         "pullRequestNumber" => pull_request_number
       }
       |> Map.reject(fn {_key, value} -> is_nil(value) end)}
    else
      path when is_list(path) -> {:error, :secret_material}
      _invalid -> {:error, :invalid_handoff}
    end
  end

  defp handoff_params(_params), do: {:error, :invalid_handoff}

  defp allowed_handoff_fields?(fields) do
    fields
    |> Map.keys()
    |> Enum.all?(&MapSet.member?(@allowed_handoff_fields, &1))
  end

  defp raw_handoff_fields_bounded?(fields) when map_size(fields) <= @maximum_raw_handoff_fields do
    Enum.all?(fields, fn
      {key, value} when is_binary(key) and is_binary(value) ->
        byte_size(key) <= 64 and String.valid?(key) and String.valid?(value) and
          not String.contains?(value, <<0>>) and
          byte_size(value) <= raw_handoff_field_limit(key)

      _field ->
        false
    end)
  end

  defp raw_handoff_fields_bounded?(_fields), do: false

  defp raw_handoff_field_limit("summary"), do: @maximum_summary_bytes
  defp raw_handoff_field_limit("tests"), do: @maximum_tests_text_bytes
  defp raw_handoff_field_limit("decisions"), do: @maximum_decisions_text_bytes
  defp raw_handoff_field_limit("blockers"), do: @maximum_blockers_text_bytes
  defp raw_handoff_field_limit("artifacts"), do: @maximum_artifacts_text_bytes
  defp raw_handoff_field_limit("commit"), do: 64
  defp raw_handoff_field_limit("pull_request_number"), do: 19
  defp raw_handoff_field_limit(_unknown_key), do: @maximum_summary_bytes

  defp bounded_required_string(fields, key, maximum_bytes) do
    case Map.get(fields, key) do
      value when is_binary(value) ->
        if byte_size(value) <= maximum_bytes and bounded_string?(value, maximum_bytes),
          do: {:ok, value},
          else: {:error, :invalid_handoff}

      _value ->
        {:error, :invalid_handoff}
    end
  end

  defp bounded_lines(fields, key, maximum_text_bytes, maximum_items, maximum_item_bytes) do
    value = Map.get(fields, key, "")

    if is_binary(value) and String.valid?(value) and byte_size(value) <= maximum_text_bytes and
         not String.contains?(value, <<0>>) do
      lines = nonblank_lines(value)

      if length(lines) <= maximum_items and
           Enum.all?(lines, &bounded_string?(&1, maximum_item_bytes)) do
        {:ok, lines}
      else
        {:error, :invalid_handoff}
      end
    else
      {:error, :invalid_handoff}
    end
  end

  defp artifact_lines(fields) do
    case bounded_lines(
           fields,
           "artifacts",
           @maximum_artifacts_text_bytes,
           @maximum_artifacts,
           @maximum_artifact_field_bytes * 2 + 4
         ) do
      {:ok, lines} -> parse_artifact_lines(lines)
      {:error, reason} -> {:error, reason}
    end
  end

  defp parse_artifact_lines(lines) do
    lines
    |> Enum.reduce_while({:ok, []}, fn line, {:ok, artifacts} ->
      case artifact_from_line(line) do
        {:ok, artifact} -> {:cont, {:ok, [artifact | artifacts]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> reverse_artifacts()
  end

  defp artifact_from_line(line) do
    case line |> String.split("::", parts: 2) |> Enum.map(&String.trim/1) do
      [label, reference] -> build_artifact(label, reference)
      _parts -> {:error, :invalid_handoff}
    end
  end

  defp build_artifact(label, reference) do
    if bounded_string?(label, @maximum_artifact_field_bytes) and
         bounded_string?(reference, @maximum_artifact_field_bytes) do
      {:ok, %{"label" => label, "reference" => reference}}
    else
      {:error, :invalid_handoff}
    end
  end

  defp reverse_artifacts({:ok, artifacts}), do: {:ok, Enum.reverse(artifacts)}
  defp reverse_artifacts({:error, reason}), do: {:error, reason}

  defp optional_positive_integer(fields, key) do
    case Map.get(fields, key) do
      nil ->
        {:ok, nil}

      value when is_binary(value) ->
        value = String.trim(value)

        cond do
          value == "" -> {:ok, nil}
          byte_size(value) > 19 or not Regex.match?(~r/\A[0-9]+\z/, value) -> {:error, :invalid_handoff}
          true -> positive_integer(value)
        end

      _value ->
        {:error, :invalid_handoff}
    end
  end

  defp positive_integer(value) do
    number = String.to_integer(value)

    if number > 0 and number <= 9_223_372_036_854_775_807,
      do: {:ok, number},
      else: {:error, :invalid_handoff}
  end

  defp nonblank_lines(value) do
    value
    |> String.split(~r/\R/u)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
  end

  defp bounded_string?(value, maximum_bytes) when is_binary(value) do
    trimmed = String.trim(value)

    trimmed != "" and String.valid?(trimmed) and byte_size(trimmed) <= maximum_bytes and
      not String.contains?(trimmed, <<0>>)
  end

  defp bounded_string?(_value, _maximum_bytes), do: false

  defp github_client do
    factory =
      Application.get_env(
        :symphony_elixir,
        @github_client_factory_config_key,
        &Integrations.github_client/0
      )

    if is_function(factory, 0) do
      case safe_dependency_call(factory) do
        {:ok, github_client} -> {:ok, github_client}
        {:error, _reason} -> {:error, :github_unavailable}
      end
    else
      {:error, :github_unavailable}
    end
  end

  defp manual_call(function, arguments) do
    service =
      Application.get_env(
        :symphony_elixir,
        @manual_service_config_key,
        ManualCoordination
      )

    if is_atom(service) and function_exported?(service, function, length(arguments)) do
      safe_dependency_call(fn -> apply(service, function, arguments) end)
    else
      {:error, :control_plane_unavailable}
    end
  end

  defp safe_dependency_call(function) do
    case function.() do
      {:ok, _value} = result -> result
      {:error, _reason} = result -> result
      _other -> {:error, :control_plane_unavailable}
    end
  rescue
    _error -> {:error, :control_plane_unavailable}
  catch
    _kind, _reason -> {:error, :control_plane_unavailable}
  end

  defp redirect_with_notice(conn, level, message) do
    conn
    |> put_flash(level, message)
    |> redirect(to: "/control-plane")
  end

  defp render_fixed_error(conn, reason) do
    {status, message} = fixed_error(reason)

    conn
    |> put_resp_header("cache-control", "no-store")
    |> put_status(status)
    |> html(message)
  end

  defp fixed_error(:invalid_decision), do: {:unprocessable_entity, "Invalid approval decision."}
  defp fixed_error(:confirmation_required), do: {:unprocessable_entity, "Exact approval input confirmation is required."}
  defp fixed_error(:invalid_manual_identifier), do: {:bad_request, "Invalid manual workflow identifier."}
  defp fixed_error(:invalid_approval_identifier), do: {:bad_request, "Invalid approval identifier."}
  defp fixed_error(:invalid_worker_identifier), do: {:bad_request, "Invalid worker identifier."}
  defp fixed_error(:invalid_job_identifier), do: {:bad_request, "Invalid job identifier."}
  defp fixed_error(:invalid_message_identifier), do: {:bad_request, "Invalid message identifier."}

  defp fixed_error(:invalid_coordination_message),
    do: {:unprocessable_entity, "Coordination message is invalid or exceeds the allowed limit."}

  defp fixed_error(:message_idempotency_conflict),
    do: {:conflict, "The coordination message identifier is already bound to different content."}

  defp fixed_error(:job_not_messageable),
    do: {:unprocessable_entity, "Only ordinary agent jobs accept next-turn coordination messages."}

  defp fixed_error(:message_not_found), do: {:not_found, "Coordination message was not found."}

  defp fixed_error(:message_not_operator_targeted),
    do: {:forbidden, "Only messages addressed to the operator can be acknowledged here."}

  defp fixed_error(:invalid_worker_action),
    do: {:unprocessable_entity, "Worker action must be exactly drain or resume."}

  defp fixed_error(:worker_action_confirmation_required),
    do: {:unprocessable_entity, "Confirm the exact worker drain or resume action."}

  defp fixed_error(:operator_not_authenticated),
    do: {:unauthorized, "Authenticated operator identity is required."}

  defp fixed_error(:invalid_operator),
    do: {:service_unavailable, "The configured operator identity is invalid."}

  defp fixed_error(:stopped_session_confirmation_required),
    do: {:unprocessable_entity, "Confirm that the manual Codex session has stopped."}

  defp fixed_error(:invalid_handoff),
    do: {:unprocessable_entity, "Handoff fields are invalid or exceed the allowed limits."}

  defp fixed_error(:secret_material),
    do: {:unprocessable_entity, "Submitted content was rejected because it appears to contain secret material."}

  defp fixed_error(reason) when reason in [:job_not_found, :reservation_not_found],
    do: {:not_found, "Manual workflow record was not found."}

  defp fixed_error(:worker_not_found), do: {:not_found, "Worker was not found."}

  defp fixed_error(:worker_credential_revoked),
    do: {:conflict, "The worker credential is revoked and cannot be resumed."}

  defp fixed_error(:worker_registration_required),
    do: {:conflict, "The current worker credential must register successfully before resume."}

  defp fixed_error(:invalid_actor),
    do: {:service_unavailable, "The configured operator identity is invalid."}

  defp fixed_error(:reservation_operator_mismatch),
    do: {:forbidden, "This reservation belongs to a different authenticated operator."}

  defp fixed_error(:reservation_expired),
    do: {:conflict, "Reservation expired. Use the explicit expired-handoff adoption action."}

  defp fixed_error(:reservation_not_expired),
    do: {:conflict, "Only an expired reservation can be adopted."}

  defp fixed_error(reason)
       when reason in [
              :job_not_reservable,
              :job_not_available,
              :job_attempts_exhausted,
              :job_dependencies_incomplete,
              :reservation_terminal,
              :reservation_not_adoptable,
              :reservation_reconciliation_in_progress,
              :reservation_release_in_progress,
              :reservation_release_conflict,
              :handoff_conflict,
              :handoff_reconciliation_conflict
            ],
       do: {:conflict, "The manual workflow state no longer permits this action."}

  defp fixed_error(reason)
       when reason in [
              :github_branch_missing,
              :github_branch_head_mismatch,
              :github_branch_changed_after_reconciliation,
              :github_pull_request_identity_mismatch,
              :github_pull_request_reference_mismatch,
              :github_repository_scope_mismatch,
              :invalid_github_pull_request_response,
              :invalid_github_pull_request_url,
              :invalid_github_reference_response,
              :ambiguous_github_pull_request_response,
              :pull_request_is_not_draft,
              :remote_branch_has_changes,
              :remote_branch_changed_during_release
            ],
       do: {:conflict, "GitHub verification did not match the reserved state; the reservation was retained."}

  defp fixed_error(:github_unavailable),
    do: {:service_unavailable, "GitHub verification is unavailable; the reservation was retained."}

  defp fixed_error(_reason),
    do: {:service_unavailable, "The control plane could not safely complete this action."}
end
