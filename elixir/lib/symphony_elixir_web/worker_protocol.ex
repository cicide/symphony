defmodule SymphonyElixirWeb.WorkerProtocol do
  @moduledoc """
  Validation and projection for version 1 of the native worker protocol.

  All inbound values are bounded before they reach the control plane. The
  outbound projection mirrors `worker/src/types.ts` and deliberately contains
  no database-only fields or credential material.
  """

  alias SymphonyElixir.ControlPlane.CoordinationContext
  alias SymphonyElixir.ControlPlane.Job
  alias SymphonyElixir.ControlPlane.Message
  alias SymphonyElixir.ControlPlane.Repository
  alias SymphonyElixir.ControlPlane.SecretGuard

  @maximum_safe_integer 9_007_199_254_740_991
  @maximum_coordination_context_bytes 65_536
  # A 200,000-byte prompt can expand by at most six times under JSON escaping.
  # Adding the 64 KiB coordination projection and every other bounded claim
  # field remains below this endpoint-specific 1.5 MiB ceiling.
  @maximum_claim_response_bytes 1_536 * 1_024
  @run_event_types ~w(
    thread_started
    turn_started
    item_started
    item_updated
    item_completed
    turn_completed
    turn_failed
    worker_error
  )
  @reasoning_efforts ~w(minimal low medium high xhigh max ultra)
  @redacted_completion_error "worker_reported_error_redacted"

  @type validation_error :: {:invalid_request, String.t()}

  @spec maximum_claim_response_bytes() :: pos_integer()
  def maximum_claim_response_bytes, do: @maximum_claim_response_bytes

  @spec validate_claim_response(map()) :: :ok | {:error, validation_error()}
  def validate_claim_response(response) when is_map(response) do
    case Jason.encode(response) do
      {:ok, encoded} when byte_size(encoded) <= @maximum_claim_response_bytes -> :ok
      _invalid -> invalid("claim response")
    end
  end

  def validate_claim_response(_response), do: invalid("claim response")

  @spec registration(map()) :: {:ok, map()} | {:error, validation_error()}
  def registration(params) when is_map(params) do
    with :ok <- reject_worker_identifier(params),
         {:ok, 1} <- required_integer(params, "protocolVersion", 1, 1),
         {:ok, name} <- required_string(params, "name", 1, 200),
         {:ok, platform} <- required_string(params, "platform", 1, 50),
         {:ok, architecture} <- required_string(params, "architecture", 1, 50),
         {:ok, capabilities} <- string_list(params, "capabilities", 64, 100),
         {:ok, max_concurrency} <- required_integer(params, "maxConcurrency", 1, 64),
         {:ok, version} <- required_string(params, "version", 1, 100) do
      {:ok,
       %{
         protocol_version: 1,
         name: name,
         platform: platform,
         architecture: architecture,
         capabilities: capabilities,
         max_concurrency: max_concurrency,
         version: version
       }}
    else
      {:ok, _unsupported_version} -> invalid("protocolVersion")
      error -> error
    end
  end

  def registration(_params), do: invalid("request body")

  @spec heartbeat(map()) :: {:ok, [Ecto.UUID.t()]} | {:error, validation_error()}
  def heartbeat(params) when is_map(params) do
    case reject_worker_identifier(params) do
      :ok -> uuid_list(params, "activeRunIds", 64)
      error -> error
    end
  end

  def heartbeat(_params), do: invalid("request body")

  @spec claim(map()) :: :ok | {:error, validation_error()}
  def claim(params) when is_map(params), do: reject_worker_identifier(params)
  def claim(_params), do: invalid("request body")

  @spec lease_credentials(map()) :: {:ok, map()} | {:error, validation_error()}
  def lease_credentials(params) when is_map(params) do
    with :ok <- reject_worker_identifier(params),
         {:ok, lease_token} <- required_string(params, "leaseToken", 32, 512),
         {:ok, fencing_token} <-
           required_integer(params, "fencingToken", 0, @maximum_safe_integer) do
      {:ok, %{lease_token: lease_token, fencing_token: fencing_token}}
    end
  end

  def lease_credentials(_params), do: invalid("request body")

  @spec repository_credential_request(map()) ::
          {:ok, %{fencing_token: non_neg_integer(), lease_token: String.t(), purpose: :fetch | :push}}
          | {:error, validation_error()}
  def repository_credential_request(params) when is_map(params) do
    with {:ok, credentials} <- lease_credentials(params),
         {:ok, purpose} <- required_member(params, "purpose", ~w(fetch push)) do
      {:ok, Map.put(credentials, :purpose, String.to_existing_atom(purpose))}
    end
  end

  def repository_credential_request(_params), do: invalid("request body")

  @spec coordination_message_query(map()) :: {:ok, map()} | {:error, validation_error()}
  def coordination_message_query(params) when is_map(params) do
    with {:ok, credentials} <- lease_credentials(params),
         {:ok, after_message_id} <- optional_uuid(params, "afterMessageId") do
      {:ok, Map.put(credentials, :after_message_id, after_message_id)}
    end
  end

  def coordination_message_query(_params), do: invalid("request body")

  @spec coordination_message(map()) :: {:ok, map()} | {:error, validation_error()}
  def coordination_message(params) when is_map(params) do
    with {:ok, credentials} <- lease_credentials(params),
         {:ok, message} <- required_map(params, "message"),
         {:ok, client_message_id} <- required_uuid(message, "clientMessageId"),
         {:ok, kind} <- required_member(message, "kind", ~w(coordination status question answer)),
         {:ok, recipient} <- optional_member(message, "recipient", ~w(operator next-agent)),
         {:ok, body} <- required_string(message, "body", 1, 8_000) do
      {:ok,
       Map.merge(credentials, %{
         client_message_id: client_message_id,
         kind: kind,
         recipient: recipient || "operator",
         body: body
       })}
    end
  end

  def coordination_message(_params), do: invalid("message")

  @spec coordination_message_acknowledgement(map()) ::
          {:ok, %{fencing_token: non_neg_integer(), lease_token: String.t(), message_ids: [Ecto.UUID.t()]}}
          | {:error, validation_error()}
  def coordination_message_acknowledgement(params) when is_map(params) do
    with {:ok, credentials} <- lease_credentials(params),
         {:ok, message_ids} <- uuid_list(params, "messageIds", 100) do
      {:ok, Map.put(credentials, :message_ids, message_ids)}
    end
  end

  def coordination_message_acknowledgement(_params), do: invalid("messageIds")

  @spec run_id(term()) :: {:ok, Ecto.UUID.t()} | {:error, validation_error()}
  def run_id(value) when is_binary(value) do
    case Ecto.UUID.cast(value) do
      {:ok, run_id} -> {:ok, run_id}
      :error -> invalid("runId")
    end
  end

  def run_id(_value), do: invalid("runId")

  @spec event(map()) :: {:ok, map()} | {:error, validation_error()}
  def event(params) when is_map(params) do
    with {:ok, event} <- required_map(params, "event"),
         {:ok, sequence} <- required_integer(event, "sequence", 1, @maximum_safe_integer),
         {:ok, kind} <- required_member(event, "type", @run_event_types),
         {:ok, occurred_at} <- required_datetime(event, "occurredAt"),
         {:ok, payload} <- required_json_map(event, "payload", 256 * 1_024) do
      {:ok,
       %{
         source_sequence: sequence,
         kind: kind,
         occurred_at: occurred_at,
         payload: payload
       }}
    end
  end

  def event(_params), do: invalid("event")

  @spec completion(map()) :: {:ok, atom(), map()} | {:error, validation_error()}
  def completion(params) when is_map(params) do
    with {:ok, completion} <- required_map(params, "completion"),
         {:ok, outcome} <- completion_outcome(completion),
         {:ok, thread_id} <- optional_string(completion, "threadId", 1, 500),
         {:ok, head_sha} <- optional_commit_sha(completion, "headSha"),
         {:ok, final_response} <- optional_string(completion, "finalResponse", 0, 16_384),
         {:ok, error} <- optional_string(completion, "error", 0, 8_192),
         {:ok, usage} <- optional_usage(completion) do
      error = redact_completion_error(error)

      metadata =
        compact_map(%{
          "head_sha" => head_sha,
          "final_response" => final_response,
          "usage" => usage
        })

      {:ok, outcome,
       compact_map(%{
         codex_thread_id: thread_id,
         error: error,
         input_tokens: Map.get(usage || %{}, "input_tokens", 0),
         output_tokens: Map.get(usage || %{}, "output_tokens", 0),
         metadata: metadata,
         event_payload: compact_map(%{"head_sha" => head_sha, "thread_id" => thread_id})
       })}
    end
  end

  def completion(_params), do: invalid("completion")

  @spec assignment(map()) :: {:ok, map()} | {:error, validation_error()}
  def assignment(claim), do: assignment(claim, [])

  @spec assignment(map(), [Message.t()]) :: {:ok, map()} | {:error, validation_error()}
  def assignment(%{job: %Job{} = job}, messages) when is_list(messages) do
    payload = job.payload

    with %Repository{} = repository <- job.repository,
         {:ok, prompt} <- required_string(payload, "prompt", 1, 200_000),
         {:ok, workspace_key} <-
           required_string_alias(payload, ["workspaceKey", "workspace_key"], 1, 120),
         {:ok, branch} <- required_string(payload, "branch", 1, 240),
         {:ok, base_sha} <- assignment_base_sha(payload),
         {:ok, codex} <- codex_assignment(payload),
         {:ok, clone_url} <- bounded_string(repository.clone_url, "repository.cloneUrl", 1, 2_000),
         {:ok, default_branch} <-
           bounded_string(repository.default_branch, "repository.defaultBranch", 1, 240),
         {:ok, coordination_messages} <- coordination_assignment(messages) do
      {:ok,
       %{
         id: job.id,
         prompt: prompt,
         workspaceKey: workspace_key,
         branch: branch,
         repository: %{
           cloneUrl: clone_url,
           defaultBranch: default_branch,
           baseSha: base_sha
         },
         codex: codex,
         coordinationMessages: coordination_messages
       }}
    else
      %Ecto.Association.NotLoaded{} -> invalid("job.repository")
      error -> error
    end
  end

  def assignment(_claim, _messages), do: invalid("job assignment")

  @spec coordination_messages([Message.t()]) :: {:ok, [map()]} | {:error, validation_error()}
  def coordination_messages(messages), do: coordination_assignment(messages)

  defp coordination_assignment(messages) when length(messages) <= 100 do
    case CoordinationContext.project_worker_messages(messages) do
      {:ok, projected} ->
        projected = Enum.map(projected, &worker_message_protocol_keys/1)

        case Jason.encode(projected) do
          {:ok, encoded} when byte_size(encoded) <= @maximum_coordination_context_bytes ->
            {:ok, projected}

          _invalid ->
            invalid("coordinationMessages")
        end

      {:error, _reason} ->
        invalid("coordinationMessages")
    end
  end

  defp coordination_assignment(_messages), do: invalid("coordinationMessages")

  # Preserve the established internal WorkerProtocol shape while the shared
  # context projector uses JSON-native keys for manifests and manual packages.
  # Jason encodes these fixed atom keys to the identical wire representation.
  defp worker_message_protocol_keys(message) do
    %{
      id: Map.fetch!(message, "id"),
      jobId: Map.fetch!(message, "jobId"),
      sender: Map.fetch!(message, "sender"),
      kind: Map.fetch!(message, "kind"),
      body: Map.fetch!(message, "body"),
      payload: Map.fetch!(message, "payload"),
      insertedAt: Map.fetch!(message, "insertedAt")
    }
  end

  defp codex_assignment(payload) do
    with {:ok, codex} <- optional_map(payload, "codex", %{}),
         {:ok, network_access} <- optional_boolean(codex, "networkAccess", false),
         {:ok, model} <- optional_string(codex, "model", 1, 100),
         {:ok, reasoning_effort} <- optional_member(codex, "reasoningEffort", @reasoning_efforts),
         {:ok, thread_id} <- optional_string(codex, "threadId", 1, 500) do
      {:ok,
       compact_map(%{
         networkAccess: network_access,
         model: model,
         reasoningEffort: reasoning_effort,
         threadId: thread_id
       })}
    end
  end

  defp assignment_base_sha(payload) do
    repository_payload = Map.get(payload, "repository", %{})

    value =
      Map.get(payload, "baseSha") ||
        Map.get(payload, "base_sha") ||
        (is_map(repository_payload) &&
           (Map.get(repository_payload, "baseSha") || Map.get(repository_payload, "base_sha")))

    commit_sha(value, "repository.baseSha")
  end

  defp completion_outcome(completion) do
    case Map.get(completion, "status") do
      "succeeded" -> {:ok, :succeeded}
      "failed" -> {:ok, :failed}
      "canceled" -> {:ok, :canceled}
      _value -> invalid("completion.status")
    end
  end

  defp optional_usage(params) do
    case Map.fetch(params, "usage") do
      :error ->
        {:ok, nil}

      {:ok, usage} when is_map(usage) and map_size(usage) <= 32 ->
        if Enum.all?(usage, &valid_usage_entry?/1),
          do: {:ok, usage},
          else: invalid("completion.usage")

      {:ok, _usage} ->
        invalid("completion.usage")
    end
  end

  defp valid_usage_entry?({key, value}) do
    is_binary(key) and byte_size(key) in 1..100 and is_integer(value) and value >= 0 and
      value <= @maximum_safe_integer
  end

  defp redact_completion_error(error) when is_binary(error) do
    if SecretGuard.secret_material_path(error), do: @redacted_completion_error, else: error
  end

  defp redact_completion_error(error), do: error

  defp optional_commit_sha(params, key) do
    case Map.fetch(params, key) do
      :error -> {:ok, nil}
      {:ok, value} -> commit_sha(value, "completion.#{key}")
    end
  end

  defp commit_sha(value, field) do
    with {:ok, sha} <- bounded_string(value, field, 40, 64),
         true <- Regex.match?(~r/\A(?:[a-fA-F0-9]{40}|[a-fA-F0-9]{64})\z/, sha) do
      {:ok, sha}
    else
      _error -> invalid(field)
    end
  end

  defp required_datetime(params, key) do
    with {:ok, value} <- required_string(params, key, 20, 40),
         {:ok, datetime, _offset} <- DateTime.from_iso8601(value) do
      {:ok, datetime}
    else
      _error -> invalid(key)
    end
  end

  defp required_uuid(params, key) do
    with {:ok, value} <- required_string(params, key, 36, 36),
         {:ok, id} <- Ecto.UUID.cast(value) do
      {:ok, id}
    else
      _error -> invalid(key)
    end
  end

  defp optional_uuid(params, key) do
    case Map.fetch(params, key) do
      :error -> {:ok, nil}
      {:ok, nil} -> {:ok, nil}
      {:ok, _value} -> required_uuid(params, key)
    end
  end

  defp required_json_map(params, key, maximum_bytes) do
    with {:ok, value} <- required_map(params, key),
         {:ok, encoded} <- Jason.encode(value),
         true <- byte_size(encoded) <= maximum_bytes do
      {:ok, value}
    else
      _error -> invalid(key)
    end
  end

  defp optional_map(params, key, default) do
    case Map.fetch(params, key) do
      :error -> {:ok, default}
      {:ok, value} when is_map(value) -> {:ok, value}
      {:ok, _value} -> invalid(key)
    end
  end

  defp required_map(params, key) do
    case Map.fetch(params, key) do
      {:ok, value} when is_map(value) -> {:ok, value}
      _value -> invalid(key)
    end
  end

  defp optional_boolean(params, key, default) do
    case Map.fetch(params, key) do
      :error -> {:ok, default}
      {:ok, value} when is_boolean(value) -> {:ok, value}
      {:ok, _value} -> invalid(key)
    end
  end

  defp required_member(params, key, allowed) do
    with {:ok, value} <- required_string(params, key, 1, 100),
         true <- value in allowed do
      {:ok, value}
    else
      _error -> invalid(key)
    end
  end

  defp optional_member(params, key, allowed) do
    case Map.fetch(params, key) do
      :error ->
        {:ok, nil}

      {:ok, value} when is_binary(value) ->
        if value in allowed, do: {:ok, value}, else: invalid(key)

      {:ok, _value} ->
        invalid(key)
    end
  end

  defp required_string(params, key, minimum, maximum) do
    case Map.fetch(params, key) do
      {:ok, value} -> bounded_string(value, key, minimum, maximum)
      :error -> invalid(key)
    end
  end

  defp required_string_alias(params, keys, minimum, maximum) do
    case Enum.find(keys, &Map.has_key?(params, &1)) do
      key when is_binary(key) ->
        bounded_string(Map.get(params, key), List.first(keys), minimum, maximum)

      nil ->
        invalid(List.first(keys))
    end
  end

  defp optional_string(params, key, minimum, maximum) do
    case Map.fetch(params, key) do
      :error -> {:ok, nil}
      {:ok, value} -> bounded_string(value, key, minimum, maximum)
    end
  end

  defp bounded_string(value, field, minimum, maximum) do
    if is_binary(value) and byte_size(value) >= minimum and byte_size(value) <= maximum do
      {:ok, value}
    else
      invalid(field)
    end
  end

  defp required_integer(params, key, minimum, maximum) do
    case Map.fetch(params, key) do
      {:ok, value} when is_integer(value) and value >= minimum and value <= maximum ->
        {:ok, value}

      _value ->
        invalid(key)
    end
  end

  defp string_list(params, key, maximum_items, maximum_item_bytes) do
    case Map.fetch(params, key) do
      {:ok, values} when is_list(values) and length(values) <= maximum_items ->
        if Enum.all?(values, &valid_list_string?(&1, maximum_item_bytes)) and
             Enum.uniq(values) == values do
          {:ok, values}
        else
          invalid(key)
        end

      _value ->
        invalid(key)
    end
  end

  defp uuid_list(params, key, maximum_items) do
    case Map.fetch(params, key) do
      {:ok, values} when is_list(values) and length(values) <= maximum_items ->
        cast_uuid_list(values, key)

      _value ->
        invalid(key)
    end
  end

  defp cast_uuid_list(values, key) do
    Enum.reduce_while(values, {:ok, []}, fn value, {:ok, ids} ->
      case Ecto.UUID.cast(value) do
        {:ok, id} -> {:cont, {:ok, [id | ids]}}
        :error -> {:halt, invalid(key)}
      end
    end)
    |> case do
      {:ok, ids} ->
        ordered_ids = Enum.reverse(ids)
        if Enum.uniq(ordered_ids) == ordered_ids, do: {:ok, ordered_ids}, else: invalid(key)

      error ->
        error
    end
  end

  defp valid_list_string?(value, maximum_bytes) do
    is_binary(value) and byte_size(value) in 1..maximum_bytes
  end

  defp reject_worker_identifier(params) do
    cond do
      Enum.any?(["workerId", "worker_id"], &Map.has_key?(params, &1)) ->
        invalid("workerId")

      Enum.any?(["credentialGeneration", "credential_generation"], &Map.has_key?(params, &1)) ->
        invalid("credentialGeneration")

      true ->
        :ok
    end
  end

  defp compact_map(map) do
    Map.reject(map, fn {_key, value} -> is_nil(value) end)
  end

  defp invalid(field), do: {:error, {:invalid_request, field}}
end
