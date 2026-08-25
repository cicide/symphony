defmodule SymphonyElixirWeb.WorkerAuth do
  @moduledoc """
  Authenticates native worker API calls with a per-worker bearer credential.
  """

  @behaviour Plug

  import Plug.Conn

  alias SymphonyElixir.ControlPlane
  alias SymphonyElixirWeb.Endpoint

  @impl Plug
  @spec init(keyword()) :: keyword()
  def init(opts), do: opts

  @impl Plug
  @spec call(Plug.Conn.t(), keyword()) :: Plug.Conn.t()
  def call(%Plug.Conn{} = conn, _opts) do
    cond do
      not worker_request?(conn) -> conn
      authenticated?(conn) -> conn
      true -> authenticate(conn)
    end
  end

  defp authenticate(conn) do
    with {:ok, token} <- bearer_token(conn),
         {:ok, worker} <- authenticator().(token),
         {:ok, auth_context} <- auth_context(worker) do
      conn
      |> assign(:worker, worker)
      |> assign(:worker_auth, auth_context)
    else
      {:error, :unavailable} -> reject(conn, :service_unavailable, "Worker authentication unavailable")
      _error -> reject(conn, :unauthorized, "Invalid worker credential")
    end
  end

  defp worker_request?(%Plug.Conn{path_info: ["api", "v1", "worker" | _rest]}), do: true
  defp worker_request?(%Plug.Conn{}), do: false

  defp authenticated?(%Plug.Conn{
         assigns: %{
           worker: %{id: worker_id, credential_generation: credential_generation},
           worker_auth: %{
             worker_id: worker_id,
             credential_generation: credential_generation
           }
         }
       })
       when is_binary(worker_id) and is_integer(credential_generation) and
              credential_generation > 0,
       do: true

  defp authenticated?(%Plug.Conn{}), do: false

  defp auth_context(%{id: worker_id, credential_generation: credential_generation})
       when is_binary(worker_id) and is_integer(credential_generation) and
              credential_generation > 0 do
    {:ok, %{worker_id: worker_id, credential_generation: credential_generation}}
  end

  defp auth_context(_worker), do: {:error, :invalid_authenticated_worker}

  defp authenticator do
    :symphony_elixir
    |> Application.get_env(Endpoint, [])
    |> Keyword.get(:worker_authenticator, &ControlPlane.authenticate_worker/1)
  end

  defp bearer_token(conn) do
    case get_req_header(conn, "authorization") do
      ["Bearer " <> token] when byte_size(token) >= 32 and byte_size(token) <= 512 -> {:ok, token}
      _headers -> {:error, :invalid_authorization}
    end
  end

  defp reject(conn, status, message) do
    body = Jason.encode!(%{error: %{code: Atom.to_string(status), message: message}})

    conn
    |> put_resp_content_type("application/json")
    |> put_resp_header("www-authenticate", "Bearer")
    |> send_resp(status, body)
    |> halt()
  end
end
