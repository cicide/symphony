defmodule SymphonyElixir.ControlPlane.Capability do
  @moduledoc """
  Canonicalizes the capability names shared by jobs and workers.

  Capability matching is exact in PostgreSQL, so every ingress must use the
  same lowercase, ASCII-only domain. This prevents syntactically valid policy
  from creating work that no correctly configured worker can claim.
  """

  alias SymphonyElixir.ControlPlane.SecretGuard

  @maximum_bytes 100
  @safe_name ~r/\A[a-z0-9][a-z0-9._-]{0,99}\z/

  @spec normalize_list(term(), pos_integer()) ::
          {:ok, [String.t()]} | {:error, :invalid_capabilities}
  def normalize_list(values, maximum_count)
      when is_list(values) and is_integer(maximum_count) and maximum_count > 0 and
             length(values) <= maximum_count do
    values
    |> Enum.reduce_while({:ok, []}, &normalize_value/2)
    |> case do
      {:ok, normalized} -> {:ok, normalized |> Enum.reverse() |> Enum.uniq()}
      {:error, :invalid_capabilities} = error -> error
    end
  end

  def normalize_list(_values, _maximum_count), do: {:error, :invalid_capabilities}

  defp normalize_value(value, {:ok, acc}) when is_binary(value) do
    normalized = value |> String.trim() |> String.downcase()

    if byte_size(normalized) in 1..@maximum_bytes and Regex.match?(@safe_name, normalized) and
         is_nil(SecretGuard.secret_material_path(normalized)) do
      {:cont, {:ok, [normalized | acc]}}
    else
      {:halt, {:error, :invalid_capabilities}}
    end
  end

  defp normalize_value(_value, _acc), do: {:halt, {:error, :invalid_capabilities}}
end
