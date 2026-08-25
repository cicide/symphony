defmodule SymphonyElixir.GitHubApp.CredentialBroker do
  @moduledoc """
  Issues least-privilege, repository-scoped GitHub credentials to a worker that
  still owns the current fenced run lease.

  Credentials are returned only to the authenticated worker HTTP boundary. They
  are never persisted, placed in a job assignment, or exposed to Codex.
  """

  alias SymphonyElixir.ControlPlane
  alias SymphonyElixir.ControlPlane.Repository
  alias SymphonyElixir.GitHubApp.Client
  alias SymphonyElixir.Integrations

  defmodule Credential do
    @moduledoc false

    @derive {Inspect, only: [:username, :expires_at]}
    defstruct [:username, :password, :expires_at]

    @type t :: %__MODULE__{
            username: String.t(),
            password: String.t(),
            expires_at: String.t()
          }
  end

  @maximum_lifetime_seconds 7_200
  @minimum_remaining_seconds 10
  @configuration_errors [
    :github_permission_scope_mismatch,
    :github_repository_scope_mismatch,
    :invalid_github_api_url,
    :invalid_github_client,
    :invalid_github_installation_id,
    :invalid_github_installation_token_response,
    :invalid_github_repository,
    :invalid_github_repository_id,
    :invalid_github_repository_url,
    :invalid_private_key,
    :invalid_request_fun,
    :missing_github_app_id,
    :missing_github_app_private_key
  ]

  @spec issue(
          Ecto.UUID.t(),
          Ecto.UUID.t(),
          pos_integer(),
          String.t(),
          non_neg_integer(),
          :fetch | :push
        ) :: {:ok, Credential.t()} | {:error, term()}
  def issue(run_id, worker_id, credential_generation, lease_token, fencing_token, purpose),
    do:
      issue(
        run_id,
        worker_id,
        credential_generation,
        lease_token,
        fencing_token,
        purpose,
        []
      )

  @spec issue(
          Ecto.UUID.t(),
          Ecto.UUID.t(),
          pos_integer(),
          String.t(),
          non_neg_integer(),
          :fetch | :push,
          keyword()
        ) :: {:ok, Credential.t()} | {:error, term()}
  def issue(
        run_id,
        worker_id,
        credential_generation,
        lease_token,
        fencing_token,
        purpose,
        opts
      )
      when purpose in [:fetch, :push] do
    case issue_credential(
           run_id,
           worker_id,
           credential_generation,
           lease_token,
           fencing_token,
           purpose,
           opts
         ) do
      {:ok, credential} ->
        {:ok, credential}

      {:error, reason} ->
        case configuration_error(reason) do
          {:ok, code} ->
            _recording_result =
              ControlPlane.record_repository_credential_configuration_error(
                run_id,
                worker_id,
                credential_generation,
                lease_token,
                fencing_token,
                code
              )

            {:error, {:repository_credential_configuration_error, code}}

          :error ->
            {:error, reason}
        end
    end
  end

  def issue(
        _run_id,
        _worker_id,
        _credential_generation,
        _lease_token,
        _fencing_token,
        _purpose,
        _opts
      ),
      do: {:error, :invalid_repository_credential_purpose}

  defp issue_credential(
         run_id,
         worker_id,
         credential_generation,
         lease_token,
         fencing_token,
         purpose,
         opts
       ) do
    with {:ok, authorization} <-
           ControlPlane.authorize_repository_credentials(
             run_id,
             worker_id,
             credential_generation,
             lease_token,
             fencing_token,
             purpose,
             Keyword.take(opts, [:now])
           ),
         :ok <- validate_repository(authorization.repository),
         {:ok, client} <- github_client(opts),
         {:ok, response} <-
           Client.repository_token(
             client,
             authorization.repository.full_name,
             authorization.repository.github_repository_id,
             repository_access(purpose)
           ),
         {:ok, expires_at} <- validate_expiry(response.expires_at, authorization.authorized_at),
         :ok <- validate_token(response.token),
         {:ok, :ok} <-
           ControlPlane.confirm_repository_credentials(
             run_id,
             worker_id,
             credential_generation,
             lease_token,
             fencing_token,
             authorization.repository
           ) do
      {:ok,
       %Credential{
         username: "x-access-token",
         password: response.token,
         expires_at: expires_at
       }}
    end
  end

  defp configuration_error(reason) when reason in @configuration_errors,
    do: {:ok, reason}

  defp configuration_error({:github_status, 400, _redacted_body}),
    do: {:ok, :github_status_400}

  defp configuration_error({:github_status, 401, _redacted_body}),
    do: {:ok, :github_status_401}

  defp configuration_error({:github_status, 403, _redacted_body}),
    do: {:ok, :github_status_403}

  defp configuration_error({:github_status, 404, _redacted_body}),
    do: {:ok, :github_status_404}

  defp configuration_error({:github_status, 422, _redacted_body}),
    do: {:ok, :github_status_422}

  defp configuration_error(_reason), do: :error

  defp github_client(opts) do
    case Keyword.fetch(opts, :github_client) do
      {:ok, %Client{} = client} -> {:ok, client}
      {:ok, _invalid_client} -> {:error, :invalid_github_client}
      :error -> Integrations.github_client()
    end
  end

  defp repository_access(:fetch), do: :read
  defp repository_access(:push), do: :write

  defp validate_repository(%Repository{
         provider: :github,
         full_name: full_name,
         github_repository_id: repository_id,
         clone_url: clone_url
       }) do
    if is_integer(repository_id) and repository_id > 0 and
         clone_url == "https://github.com/#{full_name}.git" do
      :ok
    else
      {:error, :invalid_github_repository_url}
    end
  end

  defp validate_repository(_repository), do: {:error, :invalid_github_repository}

  defp validate_expiry(expires_at, %DateTime{} = now) when is_binary(expires_at) do
    with {:ok, parsed, 0} <- DateTime.from_iso8601(expires_at),
         remaining when remaining >= @minimum_remaining_seconds <-
           DateTime.diff(parsed, now, :second),
         true <- remaining <= @maximum_lifetime_seconds do
      {:ok, DateTime.to_iso8601(parsed)}
    else
      _error -> {:error, :invalid_github_installation_token_expiry}
    end
  end

  defp validate_token(token) when is_binary(token) and byte_size(token) in 20..4_096, do: :ok
  defp validate_token(_token), do: {:error, :invalid_github_installation_token_response}
end
