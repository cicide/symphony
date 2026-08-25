defmodule SymphonyElixir.ControlPlane.PostgresIdentifier do
  @moduledoc false

  @identifier_pattern ~r/\A[a-z_][a-z0-9_]{0,62}\z/

  @doc false
  @spec quote!(term(), String.t()) :: String.t()
  def quote!(identifier, setting_name)
      when is_binary(identifier) and is_binary(setting_name) do
    if byte_size(identifier) <= 63 and Regex.match?(@identifier_pattern, identifier) do
      escaped_identifier = String.replace(identifier, ~s("), ~s(""))
      ~s("#{escaped_identifier}")
    else
      raise ArgumentError,
            "#{setting_name} must be a lowercase PostgreSQL identifier of at most 63 bytes"
    end
  end

  def quote!(_identifier, setting_name) when is_binary(setting_name) do
    raise ArgumentError,
          "#{setting_name} must be a lowercase PostgreSQL identifier of at most 63 bytes"
  end
end
