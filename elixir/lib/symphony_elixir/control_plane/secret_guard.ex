defmodule SymphonyElixir.ControlPlane.SecretGuard do
  @moduledoc """
  Rejects credential material from persisted JSONB fields and repository URLs.

  Control-plane records may contain references to externally managed credentials,
  but never the credential values themselves.
  """

  import Ecto.Changeset, only: [validate_change: 3]

  @sensitive_keys MapSet.new([
                    "access_token",
                    "api_key",
                    "authorization",
                    "client_secret",
                    "cookie",
                    "password",
                    "passwd",
                    "private_key",
                    "refresh_token",
                    "secret",
                    "secret_value",
                    "token"
                  ])

  @public_token_keys MapSet.new(["fencing_token"])

  @secret_material_patterns [
    ~r/symw_v1_[A-Za-z0-9_-]{64,255}/u,
    ~r/-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----/u,
    ~r/\b(?:gh[pousr]_[A-Za-z0-9]{20,255}|github_pat_[A-Za-z0-9_]{20,255})\b/u,
    ~r/\b(?:glpat-|lin_api_|sk_live_)[A-Za-z0-9_-]{20,255}\b/u,
    ~r/\bxox[baprs]-[A-Za-z0-9-]{20,255}\b/u,
    ~r/\b(?:AKIA|ASIA)[A-Z0-9]{16}\b/u,
    ~r/\bsk-[A-Za-z0-9_-]{20,255}\b/u,
    ~r/\beyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{10,}\b/u,
    ~r'https://(?:hooks\.slack\.com|hooks\.slack-gov\.com)/services/[A-Za-z0-9_-]+/[A-Za-z0-9_-]+/[A-Za-z0-9_-]+'iu,
    ~r{\bhttps?://[^/\s:@]+:[^@\s/]+@}u,
    ~r/\bBearer\s+[A-Za-z0-9._~+\/-]{12,4096}\b/iu,
    ~r/\b(?:access[ _-]?token|api[ _-]?key|authorization|client[ _-]?secret|password|passwd|private[ _-]?key|refresh[ _-]?token|secret)\s*[:=]\s*\S{4,}/iu
  ]

  @type secret_path :: [String.t()]

  @spec validate_json(Ecto.Changeset.t(), atom()) :: Ecto.Changeset.t()
  def validate_json(changeset, field) do
    validate_change(changeset, field, fn ^field, value ->
      case unsafe_path(value) do
        nil -> []
        path -> [{field, "must not contain secret material at #{Enum.join(path, ".")}"}]
      end
    end)
  end

  @spec validate_material(Ecto.Changeset.t(), atom()) :: Ecto.Changeset.t()
  def validate_material(changeset, field) do
    validate_change(changeset, field, fn ^field, value ->
      case secret_material_path(value) do
        nil -> []
        _path -> [{field, "must not contain secret material"}]
      end
    end)
  end

  @doc """
  Rejects unbounded, invalid, control-bearing, or secret-looking operator text.

  This is intended for persisted human-readable fields that are not JSON, such
  as audit actors and approval reasons.
  """
  @spec validate_text(Ecto.Changeset.t(), atom(), keyword()) :: Ecto.Changeset.t()
  def validate_text(changeset, field, opts) when is_atom(field) and is_list(opts) do
    maximum_bytes = Keyword.fetch!(opts, :maximum_bytes)
    allow_blank? = Keyword.get(opts, :allow_blank, true)

    validate_change(changeset, field, fn ^field, value ->
      text_validation_errors(field, value, maximum_bytes, allow_blank?)
    end)
  end

  defp text_validation_errors(_field, nil, _maximum_bytes, _allow_blank?), do: []

  defp text_validation_errors(field, value, _maximum_bytes, _allow_blank?)
       when not is_binary(value),
       do: [{field, "must be valid UTF-8 text"}]

  defp text_validation_errors(field, value, maximum_bytes, allow_blank?) do
    cond do
      not String.valid?(value) ->
        [{field, "must be valid UTF-8 text"}]

      byte_size(value) > maximum_bytes ->
        [{field, "must be at most #{maximum_bytes} bytes"}]

      blank_disallowed?(value, allow_blank?) ->
        [{field, "must not be blank"}]

      Regex.match?(~r/[\x00-\x1f\x7f]/u, value) ->
        [{field, "must not contain control characters"}]

      secret_material_path(value) ->
        [{field, "must not contain secret material"}]

      true ->
        []
    end
  end

  defp blank_disallowed?(_value, true), do: false
  defp blank_disallowed?(value, false), do: String.trim(value) == ""

  @spec validate_credential_free_url(Ecto.Changeset.t(), atom()) :: Ecto.Changeset.t()
  def validate_credential_free_url(changeset, field) do
    validate_change(changeset, field, fn ^field, value ->
      case URI.parse(value) do
        %URI{userinfo: userinfo} when is_binary(userinfo) and userinfo != "" ->
          [{field, "must not embed credentials"}]

        _uri ->
          []
      end
    end)
  end

  @spec secret_path(term()) :: secret_path() | nil
  def secret_path(value), do: find_secret_path(value, [])

  @spec secret_material_path(term()) :: secret_path() | nil
  def secret_material_path(value), do: find_secret_material_path(value, [])

  @spec unsafe_path(term()) :: secret_path() | nil
  def unsafe_path(value), do: secret_path(value) || secret_material_path(value)

  defp find_secret_path(value, path) when is_map(value) do
    Enum.find_value(value, fn {key, nested_value} ->
      normalized_key = normalize_key(key)
      nested_path = path ++ [normalized_key]

      if sensitive_key?(normalized_key) do
        nested_path
      else
        find_secret_path(nested_value, nested_path)
      end
    end)
  end

  defp find_secret_path(value, path) when is_list(value) do
    value
    |> Enum.with_index()
    |> Enum.find_value(fn {nested_value, index} ->
      find_secret_path(nested_value, path ++ [Integer.to_string(index)])
    end)
  end

  defp find_secret_path(_value, _path), do: nil

  defp find_secret_material_path(value, path) when is_map(value) do
    Enum.find_value(value, fn {key, nested_value} ->
      find_secret_material_path(nested_value, path ++ [normalize_key(key)])
    end)
  end

  defp find_secret_material_path(value, path) when is_list(value) do
    value
    |> Enum.with_index()
    |> Enum.find_value(fn {nested_value, index} ->
      find_secret_material_path(nested_value, path ++ [Integer.to_string(index)])
    end)
  end

  defp find_secret_material_path(value, path) when is_binary(value) do
    if Enum.any?(@secret_material_patterns, &Regex.match?(&1, value)), do: path, else: nil
  end

  defp find_secret_material_path(_value, _path), do: nil

  defp sensitive_key?(normalized_key) do
    not MapSet.member?(@public_token_keys, normalized_key) and
      (MapSet.member?(@sensitive_keys, normalized_key) or
         String.ends_with?(normalized_key, [
           "_api_key",
           "_credential",
           "_credentials",
           "_password",
           "_private_key",
           "_secret",
           "_token"
         ]))
  end

  defp normalize_key(key) do
    key
    |> to_string()
    |> String.downcase()
    |> String.replace(~r/[^a-z0-9]+/u, "_")
    |> String.trim("_")
  end
end
