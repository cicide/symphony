defmodule SymphonyElixir.ControlPlane.WorkerCredential do
  @moduledoc """
  Generates recognizable, high-entropy worker bearer credentials.

  The versioned prefix lets secret guards and publication scanners distinguish
  a worker bearer from ordinary base64url data. Authentication remains digest
  based, so previously issued unprefixed credentials continue to authenticate
  until the operator rotates them.
  """

  @prefix "symw_v1_"
  @entropy_bytes 48

  @spec generate() :: String.t()
  def generate do
    @prefix <> Base.url_encode64(:crypto.strong_rand_bytes(@entropy_bytes), padding: false)
  end
end
