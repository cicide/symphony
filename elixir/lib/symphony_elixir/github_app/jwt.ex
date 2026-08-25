defmodule SymphonyElixir.GitHubApp.JWT do
  @moduledoc """
  Generates the short-lived RS256 JSON Web Token used to authenticate a GitHub App.
  """

  @clock_skew_seconds 60
  @lifetime_seconds 9 * 60

  @spec generate(String.t() | pos_integer(), String.t()) :: {:ok, String.t()} | {:error, :invalid_private_key}
  def generate(issuer, private_key_pem) do
    generate(issuer, private_key_pem, DateTime.utc_now())
  end

  @spec generate(String.t() | pos_integer(), String.t(), DateTime.t()) ::
          {:ok, String.t()} | {:error, :invalid_private_key}
  def generate(issuer, private_key_pem, %DateTime{} = now) when is_binary(private_key_pem) do
    with {:ok, private_key} <- decode_private_key(private_key_pem) do
      now_seconds = DateTime.to_unix(now)

      header = encode_segment(%{"alg" => "RS256", "typ" => "JWT"})

      claims =
        encode_segment(%{
          "iat" => now_seconds - @clock_skew_seconds,
          "exp" => now_seconds + @lifetime_seconds,
          "iss" => to_string(issuer)
        })

      signing_input = header <> "." <> claims
      signature = :public_key.sign(signing_input, :sha256, private_key)
      {:ok, signing_input <> "." <> Base.url_encode64(signature, padding: false)}
    end
  rescue
    _error -> {:error, :invalid_private_key}
  end

  defp decode_private_key(private_key_pem) do
    case :public_key.pem_decode(private_key_pem) do
      [entry | _rest] -> {:ok, :public_key.pem_entry_decode(entry)}
      [] -> {:error, :invalid_private_key}
    end
  rescue
    _error -> {:error, :invalid_private_key}
  end

  defp encode_segment(value) do
    value
    |> Jason.encode!()
    |> Base.url_encode64(padding: false)
  end
end
