defmodule SymphonyElixir.ControlPlane.CoordinationContext do
  @moduledoc """
  Builds and reads immutable, bounded coordination-context manifests.

  A manifest freezes message membership for one automated run or manual
  reservation. Source messages remain the durable history; the manifest stores
  only their ordered identifiers, bounded projection metadata, and a canonical
  versioned integrity binding over every projected field plus hidden recipient.
  """

  import Ecto.Query

  alias SymphonyElixir.ControlPlane.Digest
  alias SymphonyElixir.ControlPlane.JobDependency
  alias SymphonyElixir.ControlPlane.Message
  alias SymphonyElixir.ControlPlane.SecretGuard
  alias SymphonyElixir.Repo

  @worker_maximum_messages 100
  @worker_maximum_bytes 65_536
  @manual_maximum_messages 25
  @manual_maximum_bytes 80_000
  @worker_visible_recipients ["all", "next-agent", "worker"]
  @selection "newest-bounded-oldest-first-v1"
  @integrity_domain "symphony-coordination-context-v2"

  @type manifest :: %{String.t() => term()}

  @spec worker_manifest(Ecto.UUID.t(), DateTime.t()) ::
          {:ok, manifest()} | {:error, atom()}
  def worker_manifest(job_id, %DateTime{} = snapshot_at) do
    build_manifest(
      visible_job_ids(job_id, true),
      snapshot_at,
      @worker_maximum_messages,
      @worker_maximum_bytes,
      :worker
    )
  end

  @spec manual_manifest(Ecto.UUID.t(), DateTime.t()) ::
          {:ok, manifest()} | {:error, atom()}
  def manual_manifest(job_id, %DateTime{} = snapshot_at) do
    build_manifest(
      visible_job_ids(job_id, false),
      snapshot_at,
      @manual_maximum_messages,
      @manual_maximum_bytes,
      :manual
    )
  end

  @spec worker_page(manifest(), Ecto.UUID.t() | nil, pos_integer()) ::
          {:ok, %{messages: [Message.t()], next_after_message_id: Ecto.UUID.t() | nil}}
          | {:error, atom()}
  def worker_page(manifest, after_message_id, limit) when is_integer(limit) and limit > 0 do
    with {:ok, ids} <- manifest_ids(manifest, @worker_maximum_messages, @worker_maximum_bytes),
         {:ok, messages} <- load_messages(ids),
         {:ok, projected} <- project_worker_messages(messages),
         :ok <- verify_projection(manifest, messages, projected, :worker),
         {:ok, offset} <- cursor_offset(ids, after_message_id) do
      page_messages = Enum.slice(messages, offset, limit)
      consumed = offset + length(page_messages)

      {:ok,
       %{
         messages: page_messages,
         next_after_message_id: if(consumed < length(messages), do: List.last(page_messages).id)
       }}
    end
  end

  def worker_page(_manifest, _after_message_id, _limit),
    do: {:error, :invalid_coordination_limit}

  @spec manual_messages(manifest()) :: {:ok, [map()]} | {:error, atom()}
  def manual_messages(manifest) do
    with {:ok, ids} <- manifest_ids(manifest, @manual_maximum_messages, @manual_maximum_bytes),
         {:ok, messages} <- load_messages(ids),
         {:ok, projected} <- project_manual_messages(messages),
         :ok <- verify_projection(manifest, messages, projected, :manual) do
      {:ok, projected}
    end
  end

  @spec ensure_acknowledgeable(manifest(), [Ecto.UUID.t()]) :: :ok | {:error, atom()}
  def ensure_acknowledgeable(manifest, requested_ids) when is_list(requested_ids) do
    with {:ok, selected_ids} <-
           manifest_ids(manifest, @worker_maximum_messages, @worker_maximum_bytes) do
      if MapSet.subset?(MapSet.new(requested_ids), MapSet.new(selected_ids)),
        do: :ok,
        else: {:error, :invalid_coordination_message_ids}
    end
  end

  def ensure_acknowledgeable(_manifest, _requested_ids),
    do: {:error, :invalid_coordination_message_ids}

  @spec summary(manifest()) :: map()
  def summary(manifest) when is_map(manifest) do
    %{
      candidateCount: Map.get(manifest, "candidateCount", 0),
      selectedCount: Map.get(manifest, "selectedCount", 0),
      omittedCount: Map.get(manifest, "omittedCount", 0),
      encodedBytes: Map.get(manifest, "encodedBytes", 2),
      truncated: Map.get(manifest, "truncated", false),
      selection: Map.get(manifest, "selection", @selection),
      snapshotAt: Map.get(manifest, "snapshotAt")
    }
  end

  def summary(_manifest), do: summary(%{})

  @spec project_worker_messages([Message.t()]) :: {:ok, [map()]} | {:error, atom()}
  def project_worker_messages(messages) when is_list(messages) do
    project_messages(messages, :worker)
  end

  @spec project_manual_messages([Message.t()]) :: {:ok, [map()]} | {:error, atom()}
  def project_manual_messages(messages) when is_list(messages) do
    project_messages(messages, :manual)
  end

  defp build_manifest(job_ids, snapshot_at, maximum_messages, maximum_bytes, mode) do
    rows = newest_message_rows(job_ids, snapshot_at, maximum_messages)

    candidate_count =
      case rows do
        [{_message, count} | _rest] -> count
        [] -> 0
      end

    with {:ok, selected} <- select_messages(rows, mode, maximum_bytes, []) do
      # `selected` is accumulated by prepending while the query walks newest to
      # oldest, so it is already in the oldest-first presentation order.
      messages = Enum.map(selected, &elem(&1, 0))
      projected = Enum.map(selected, &elem(&1, 1))
      message_ids = Enum.map(messages, & &1.id)
      encoded_bytes = encoded_size(projected)
      selected_count = length(message_ids)

      {:ok,
       %{
         "version" => 2,
         "messageIds" => message_ids,
         "candidateCount" => candidate_count,
         "selectedCount" => selected_count,
         "omittedCount" => candidate_count - selected_count,
         "encodedBytes" => encoded_bytes,
         "truncated" => selected_count < candidate_count,
         "selection" => @selection,
         "integrityDigest" => integrity_digest(messages, projected, mode),
         "snapshotAt" => DateTime.to_iso8601(snapshot_at)
       }}
    end
  end

  defp newest_message_rows([], _snapshot_at, _maximum_messages), do: []

  defp newest_message_rows(job_ids, snapshot_at, maximum_messages) do
    Message
    |> where(
      [message],
      message.job_id in ^job_ids and message.recipient in ^@worker_visible_recipients and
        message.inserted_at <= ^snapshot_at
    )
    |> windows([message], all_candidates: [])
    |> order_by([message], desc: message.inserted_at, desc: message.id)
    |> limit(^maximum_messages)
    |> select([message], {message, over(count(message.id), :all_candidates)})
    |> Repo.all()
  end

  # Rows arrive newest-first. Once a valid message would exceed the byte budget,
  # older messages are deliberately left as durable history instead of allowing
  # a stale backlog to starve current handoffs.
  defp select_messages([], _mode, _maximum_bytes, selected), do: {:ok, selected}

  defp select_messages([{message, _count} | rest], mode, maximum_bytes, selected) do
    case project_message(message, mode) do
      {:ok, projected} ->
        candidate = [{message, projected} | selected]
        candidate_projection = candidate |> Enum.map(&elem(&1, 1)) |> Enum.reverse()

        if encoded_size(candidate_projection) <= maximum_bytes do
          select_messages(rest, mode, maximum_bytes, candidate)
        else
          {:ok, selected}
        end

      {:error, :coordination_message_too_large} ->
        select_messages(rest, mode, maximum_bytes, selected)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp project_messages(messages, mode) do
    Enum.reduce_while(messages, {:ok, []}, fn message, {:ok, projected} ->
      case project_message(message, mode) do
        {:ok, value} -> {:cont, {:ok, [value | projected]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, projected} -> {:ok, Enum.reverse(projected)}
      error -> error
    end
  end

  defp project_message(%Message{} = message, mode) do
    payload_limit = if mode == :worker, do: 24_000, else: 8_000

    with true <- valid_string?(message.id, 200),
         true <- valid_string?(message.job_id, 200),
         true <- valid_string?(message.sender, 200),
         true <- valid_string?(message.body, 8_000),
         true <- message.kind in [:coordination, :status, :question, :answer, :system],
         true <- is_map(message.payload) and map_size(message.payload) <= 64,
         nil <- SecretGuard.unsafe_path(message.payload),
         {:ok, payload_json} <- Jason.encode(message.payload),
         true <- byte_size(payload_json) <= payload_limit,
         %DateTime{} = inserted_at <- message.inserted_at do
      base = %{
        "id" => message.id,
        "jobId" => message.job_id,
        "sender" => message.sender,
        "kind" => Atom.to_string(message.kind),
        "body" => message.body,
        "payload" => message.payload,
        "insertedAt" => DateTime.to_iso8601(inserted_at)
      }

      projected = if mode == :manual, do: Map.put(base, "recipient", message.recipient), else: base
      guarded_projection = Map.put(base, "recipient", message.recipient)

      cond do
        message.recipient not in @worker_visible_recipients ->
          {:error, :invalid_coordination_context}

        SecretGuard.unsafe_path(guarded_projection) ->
          {:error, :secret_material}

        true ->
          {:ok, projected}
      end
    else
      path when is_list(path) -> {:error, :secret_material}
      false -> {:error, :coordination_message_too_large}
      _invalid -> {:error, :invalid_coordination_context}
    end
  end

  defp project_message(_message, _mode), do: {:error, :invalid_coordination_context}

  defp load_messages([]), do: {:ok, []}

  defp load_messages(ids) do
    messages = Message |> where([message], message.id in ^ids) |> Repo.all()
    by_id = Map.new(messages, &{&1.id, &1})
    order_messages(ids, by_id, [])
  end

  defp order_messages([], _by_id, ordered), do: {:ok, Enum.reverse(ordered)}

  defp order_messages([id | rest], by_id, ordered) do
    case Map.fetch(by_id, id) do
      {:ok, message} -> order_messages(rest, by_id, [message | ordered])
      :error -> {:error, :invalid_coordination_context}
    end
  end

  defp manifest_ids(manifest, maximum_messages, maximum_bytes) when is_map(manifest) do
    ids = Map.get(manifest, "messageIds")
    selected_count = Map.get(manifest, "selectedCount")
    candidate_count = Map.get(manifest, "candidateCount")
    omitted_count = Map.get(manifest, "omittedCount")
    encoded_bytes = Map.get(manifest, "encodedBytes")
    integrity_digest = Map.get(manifest, "integrityDigest")

    valid? =
      Enum.all?([
        Map.get(manifest, "version") == 2,
        valid_manifest_ids?(ids, maximum_messages),
        valid_manifest_counts?(ids, selected_count, candidate_count, omitted_count),
        valid_manifest_encoding?(manifest, encoded_bytes, omitted_count, maximum_bytes),
        Map.get(manifest, "selection") == @selection,
        valid_manifest_digest?(integrity_digest),
        valid_snapshot_at?(Map.get(manifest, "snapshotAt"))
      ])

    if valid?, do: {:ok, ids}, else: {:error, :invalid_coordination_context}
  end

  defp manifest_ids(_manifest, _maximum_messages, _maximum_bytes),
    do: {:error, :invalid_coordination_context}

  defp valid_manifest_ids?(ids, maximum_messages) when is_list(ids) do
    length(ids) <= maximum_messages and Enum.uniq(ids) == ids and
      Enum.all?(ids, &match?({:ok, _uuid}, Ecto.UUID.cast(&1)))
  end

  defp valid_manifest_ids?(_ids, _maximum_messages), do: false

  defp valid_manifest_counts?(ids, selected_count, candidate_count, omitted_count)
       when is_list(ids) and is_integer(selected_count) and is_integer(candidate_count) and
              is_integer(omitted_count) do
    selected_count == length(ids) and candidate_count >= selected_count and
      omitted_count == candidate_count - selected_count
  end

  defp valid_manifest_counts?(_ids, _selected_count, _candidate_count, _omitted_count), do: false

  defp valid_manifest_encoding?(manifest, encoded_bytes, omitted_count, maximum_bytes)
       when is_integer(encoded_bytes) and is_integer(omitted_count) do
    encoded_bytes in 2..maximum_bytes and
      Map.get(manifest, "truncated") == omitted_count > 0
  end

  defp valid_manifest_encoding?(_manifest, _encoded_bytes, _omitted_count, _maximum_bytes),
    do: false

  defp valid_manifest_digest?(integrity_digest) when is_binary(integrity_digest),
    do: Regex.match?(~r/\A[a-f0-9]{64}\z/, integrity_digest)

  defp valid_manifest_digest?(_integrity_digest), do: false

  defp verify_projection(manifest, messages, projected, mode) do
    valid? =
      encoded_size(projected) == Map.get(manifest, "encodedBytes") and
        integrity_digest(messages, projected, mode) == Map.get(manifest, "integrityDigest")

    if valid?, do: :ok, else: {:error, :invalid_coordination_context}
  end

  defp integrity_digest(messages, projected, mode)
       when length(messages) == length(projected) and mode in [:worker, :manual] do
    entries =
      Enum.zip_with(messages, projected, fn message, projection ->
        %{"projection" => projection, "recipient" => message.recipient}
      end)

    Digest.sha256(%{
      "domain" => @integrity_domain,
      "mode" => Atom.to_string(mode),
      "orderedMessages" => entries
    })
  end

  defp cursor_offset(_ids, nil), do: {:ok, 0}

  defp cursor_offset(ids, cursor) do
    case Enum.find_index(ids, &(&1 == cursor)) do
      nil -> {:error, :invalid_coordination_cursor}
      index -> {:ok, index + 1}
    end
  end

  defp visible_job_ids(job_id, include_current?) do
    prerequisite_ids =
      JobDependency
      |> where([dependency], dependency.job_id == ^job_id)
      |> select([dependency], dependency.depends_on_job_id)
      |> Repo.all()

    if include_current?, do: [job_id | prerequisite_ids], else: prerequisite_ids
  end

  defp encoded_size(value), do: value |> Jason.encode_to_iodata!() |> IO.iodata_length()

  defp valid_string?(value, maximum_bytes) when is_binary(value) do
    value != "" and String.valid?(value) and byte_size(value) <= maximum_bytes and
      not String.contains?(value, <<0>>)
  end

  defp valid_string?(_value, _maximum_bytes), do: false

  defp valid_snapshot_at?(value) when is_binary(value),
    do: match?({:ok, _datetime, _offset}, DateTime.from_iso8601(value))

  defp valid_snapshot_at?(_value), do: false
end
