defmodule SymphonyElixir.ControlPlane.Digest do
  @moduledoc """
  Stable SHA-256 digests for approval inputs and high-entropy worker tokens.
  """

  @spec sha256(term()) :: String.t()
  def sha256(value) do
    :crypto.hash(:sha256, canonical_json(value))
    |> Base.encode16(case: :lower)
  end

  @spec secret_digest(String.t()) :: String.t()
  def secret_digest(value) when is_binary(value) do
    :crypto.hash(:sha256, value)
    |> Base.encode16(case: :lower)
  end

  @spec secret_matches?(String.t(), String.t()) :: boolean()
  def secret_matches?(value, expected_digest) when is_binary(value) and is_binary(expected_digest) do
    actual_digest = secret_digest(value)

    byte_size(actual_digest) == byte_size(expected_digest) and
      :crypto.hash_equals(actual_digest, expected_digest)
  end

  defp canonical_json(value) do
    value
    |> canonical_json_iodata()
    |> IO.iodata_to_binary()
  end

  defp canonical_json_iodata(value) when is_map(value) do
    entries =
      value
      |> Enum.map(fn {key, nested_value} -> {to_string(key), nested_value} end)
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.map(fn {key, nested_value} -> [Jason.encode_to_iodata!(key), ?:, canonical_json_iodata(nested_value)] end)

    [?{, Enum.intersperse(entries, ?,), ?}]
  end

  defp canonical_json_iodata(value) when is_list(value) do
    [?[, value |> Enum.map(&canonical_json_iodata/1) |> Enum.intersperse(?,), ?]]
  end

  defp canonical_json_iodata(value) when is_atom(value) and value not in [true, false, nil] do
    Jason.encode_to_iodata!(Atom.to_string(value))
  end

  defp canonical_json_iodata(value), do: Jason.encode_to_iodata!(value)
end
