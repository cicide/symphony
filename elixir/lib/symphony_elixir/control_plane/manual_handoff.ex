defmodule SymphonyElixir.ControlPlane.ManualHandoff do
  @moduledoc """
  Validates and normalizes the bounded, credential-free result from a manual
  Codex App session.

  Repository, branch, base commit, pull-request title/body, and URLs are not
  accepted here. Those operational identities come only from the reservation.
  """

  alias SymphonyElixir.ControlPlane.Digest
  alias SymphonyElixir.ControlPlane.SecretGuard

  @maximum_encoded_bytes 24_000
  @maximum_summary_bytes 4_000
  @maximum_list_entry_bytes 1_000
  @maximum_artifact_field_bytes 500
  @maximum_tests 50
  @maximum_decisions 20
  @maximum_blockers 20
  @maximum_artifacts 20
  @safe_sha ~r/\A(?:[a-fA-F0-9]{40}|[a-fA-F0-9]{64})\z/
  @url_like ~r/\A[A-Za-z][A-Za-z0-9+.-]*:\/\//u

  @type normalized :: %{
          required(String.t()) => String.t() | pos_integer() | [String.t()] | [map()]
        }

  @spec validate(term()) :: {:ok, normalized()} | {:error, :invalid_handoff | :secret_material}
  def validate(attrs) when is_map(attrs) do
    with nil <- SecretGuard.unsafe_path(attrs),
         {:ok, fields} <- normalize_fields(attrs),
         {:ok, summary} <- required_string(fields, "summary", @maximum_summary_bytes),
         {:ok, tests} <- string_list(fields, "tests", @maximum_tests),
         {:ok, decisions} <- string_list(fields, "decisions", @maximum_decisions),
         {:ok, blockers} <- string_list(fields, "blockers", @maximum_blockers),
         {:ok, artifacts} <- artifact_list(fields),
         {:ok, commit} <- commit_sha(fields),
         {:ok, pull_request_number} <- pull_request_number(fields),
         normalized <-
           compact(%{
             "summary" => summary,
             "tests" => tests,
             "decisions" => decisions,
             "blockers" => blockers,
             "artifacts" => artifacts,
             "commit" => commit,
             "pullRequestNumber" => pull_request_number
           }),
         nil <- SecretGuard.unsafe_path(normalized),
         {:ok, encoded} <- Jason.encode(normalized),
         true <- byte_size(encoded) <= @maximum_encoded_bytes do
      {:ok, normalized}
    else
      path when is_list(path) -> {:error, :secret_material}
      _invalid -> {:error, :invalid_handoff}
    end
  end

  def validate(_attrs), do: {:error, :invalid_handoff}

  @spec digest(normalized()) :: String.t()
  def digest(handoff) when is_map(handoff), do: Digest.sha256(handoff)

  defp normalize_fields(attrs) do
    Enum.reduce_while(attrs, {:ok, %{}}, &normalize_field/2)
  end

  defp normalize_field({key, value}, {:ok, normalized}) do
    case normalize_key(key) do
      nil -> {:halt, {:error, :invalid_handoff}}
      normalized_key -> put_normalized_field(normalized, normalized_key, value)
    end
  end

  defp put_normalized_field(normalized, normalized_key, value) do
    if Map.has_key?(normalized, normalized_key) do
      {:halt, {:error, :invalid_handoff}}
    else
      {:cont, {:ok, Map.put(normalized, normalized_key, value)}}
    end
  end

  defp normalize_key(:summary), do: "summary"
  defp normalize_key("summary"), do: "summary"
  defp normalize_key(:tests), do: "tests"
  defp normalize_key("tests"), do: "tests"
  defp normalize_key(:decisions), do: "decisions"
  defp normalize_key("decisions"), do: "decisions"
  defp normalize_key(:blockers), do: "blockers"
  defp normalize_key("blockers"), do: "blockers"
  defp normalize_key(:artifacts), do: "artifacts"
  defp normalize_key("artifacts"), do: "artifacts"
  defp normalize_key(:commit), do: "commit"
  defp normalize_key("commit"), do: "commit"
  defp normalize_key(:pull_request_number), do: "pullRequestNumber"
  defp normalize_key("pull_request_number"), do: "pullRequestNumber"
  defp normalize_key("pullRequestNumber"), do: "pullRequestNumber"
  defp normalize_key(_key), do: nil

  defp required_string(fields, key, maximum_bytes) do
    case Map.get(fields, key) do
      value when is_binary(value) -> bounded_nonblank_string(value, maximum_bytes)
      _value -> {:error, :invalid_handoff}
    end
  end

  defp string_list(fields, key, maximum_items) do
    values = Map.get(fields, key, [])

    if is_list(values) and length(values) <= maximum_items do
      reduce_strings(values, [])
    else
      {:error, :invalid_handoff}
    end
  end

  defp reduce_strings([], values), do: {:ok, Enum.reverse(values)}

  defp reduce_strings([value | rest], values) when is_binary(value) do
    case bounded_nonblank_string(value, @maximum_list_entry_bytes) do
      {:ok, normalized} -> reduce_strings(rest, [normalized | values])
      {:error, reason} -> {:error, reason}
    end
  end

  defp reduce_strings(_values, _accumulator), do: {:error, :invalid_handoff}

  defp artifact_list(fields) do
    artifacts = Map.get(fields, "artifacts", [])

    if is_list(artifacts) and length(artifacts) <= @maximum_artifacts do
      reduce_artifacts(artifacts, [])
    else
      {:error, :invalid_handoff}
    end
  end

  defp reduce_artifacts([], artifacts), do: {:ok, Enum.reverse(artifacts)}

  defp reduce_artifacts([artifact | rest], artifacts) when is_map(artifact) do
    with {:ok, fields} <- normalize_artifact_fields(artifact),
         {:ok, label} <- required_string(fields, "label", @maximum_artifact_field_bytes),
         {:ok, reference} <-
           required_string(fields, "reference", @maximum_artifact_field_bytes),
         false <- Regex.match?(@url_like, reference) do
      reduce_artifacts(rest, [%{"label" => label, "reference" => reference} | artifacts])
    else
      _invalid -> {:error, :invalid_handoff}
    end
  end

  defp reduce_artifacts(_artifacts, _accumulator), do: {:error, :invalid_handoff}

  defp normalize_artifact_fields(artifact) do
    Enum.reduce_while(artifact, {:ok, %{}}, fn {key, value}, {:ok, normalized} ->
      normalized_key = artifact_key(key)

      cond do
        is_nil(normalized_key) ->
          {:halt, {:error, :invalid_handoff}}

        Map.has_key?(normalized, normalized_key) ->
          {:halt, {:error, :invalid_handoff}}

        true ->
          {:cont, {:ok, Map.put(normalized, normalized_key, value)}}
      end
    end)
  end

  defp artifact_key(:label), do: "label"
  defp artifact_key("label"), do: "label"
  defp artifact_key(:reference), do: "reference"
  defp artifact_key("reference"), do: "reference"
  defp artifact_key(_key), do: nil

  defp commit_sha(fields) do
    case Map.get(fields, "commit") do
      value when is_binary(value) ->
        value = String.trim(value)

        if Regex.match?(@safe_sha, value),
          do: {:ok, String.downcase(value)},
          else: {:error, :invalid_handoff}

      _value ->
        {:error, :invalid_handoff}
    end
  end

  defp pull_request_number(fields) do
    case Map.get(fields, "pullRequestNumber") do
      nil -> {:ok, nil}
      number when is_integer(number) and number > 0 and number <= 9_223_372_036_854_775_807 -> {:ok, number}
      _number -> {:error, :invalid_handoff}
    end
  end

  defp bounded_nonblank_string(value, maximum_bytes) do
    value = String.trim(value)

    if value != "" and String.valid?(value) and not String.contains?(value, <<0>>) and
         byte_size(value) <= maximum_bytes do
      {:ok, value}
    else
      {:error, :invalid_handoff}
    end
  end

  defp compact(map), do: Map.reject(map, fn {_key, value} -> is_nil(value) end)
end
