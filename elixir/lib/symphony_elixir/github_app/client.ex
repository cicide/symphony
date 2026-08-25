defmodule SymphonyElixir.GitHubApp.Client do
  @moduledoc """
  Bounded GitHub App operations for feature branches and draft pull requests.

  This client intentionally has no merge, deployment, secret, repository
  administration, or arbitrary REST operation.
  """

  alias SymphonyElixir.ControlPlane.SystemState
  alias SymphonyElixir.GitHubApp.JWT
  alias SymphonyElixir.Integrations.BoundedResponse

  @api_version "2026-03-10"
  @default_api_url "https://api.github.com"
  @max_response_bytes 2 * 1_024 * 1_024
  @safe_branch ~r/^codex\/[A-Za-z0-9][A-Za-z0-9._\/-]{0,199}$/
  @safe_ref ~r/^[A-Za-z0-9][A-Za-z0-9._\/-]{0,199}$/
  @safe_repository_segment ~r/^[A-Za-z0-9][A-Za-z0-9_.-]*$/
  @tracking_permissions %{
    "checks" => "read",
    "pull_requests" => "read",
    "statuses" => "read"
  }
  @review_states %{
    "APPROVED" => :approved,
    "CHANGES_REQUESTED" => :changes_requested,
    "PENDING" => :pending,
    "COMMENTED" => :commented,
    "DISMISSED" => :dismissed
  }

  @type request_fun :: (keyword() -> {:ok, map()} | {:error, term()})
  @type t :: %__MODULE__{
          app_id: String.t(),
          installation_id: pos_integer(),
          private_key_pem: String.t(),
          api_url: String.t(),
          request_fun: request_fun()
        }

  @derive {Inspect, only: [:app_id, :installation_id, :api_url]}
  defstruct [:app_id, :installation_id, :private_key_pem, :api_url, :request_fun]

  defmodule InstallationToken do
    @moduledoc false

    @derive {Inspect, only: [:expires_at, :repository_id, :repository_full_name, :permissions]}
    defstruct [:token, :expires_at, :repository_id, :repository_full_name, :permissions]

    @type t :: %__MODULE__{
            token: String.t(),
            expires_at: String.t(),
            repository_id: pos_integer(),
            repository_full_name: String.t(),
            permissions: map()
          }
  end

  defmodule PullRequestSnapshot do
    @moduledoc false

    @derive {Inspect,
             only: [
               :repository_id,
               :repository_full_name,
               :number,
               :url,
               :head_branch,
               :head_sha,
               :base_branch,
               :draft,
               :state,
               :check_state,
               :review_state,
               :check_run_count,
               :status_context_count,
               :review_count
             ]}
    defstruct [
      :repository_id,
      :repository_full_name,
      :number,
      :url,
      :head_branch,
      :head_sha,
      :base_branch,
      :draft,
      :state,
      :check_state,
      :review_state,
      :check_run_count,
      :status_context_count,
      :review_count,
      :requested_review_count
    ]

    @type t :: %__MODULE__{
            repository_id: pos_integer(),
            repository_full_name: String.t(),
            number: pos_integer(),
            url: String.t(),
            head_branch: String.t(),
            head_sha: String.t(),
            base_branch: String.t(),
            draft: boolean(),
            state: :open | :closed | :merged | :unknown,
            check_state: :pending | :success | :failure | :unknown,
            review_state: :none | :pending | :approved | :changes_requested | :unknown,
            check_run_count: 0..100,
            status_context_count: 0..100,
            review_count: 0..100,
            requested_review_count: 0..200
          }
  end

  @spec new(keyword()) :: {:ok, t()} | {:error, atom()}
  def new(opts) do
    app_id = opts |> Keyword.get(:app_id) |> normalize_string()
    private_key_pem = opts |> Keyword.get(:private_key_pem) |> normalize_string()
    api_url = opts |> Keyword.get(:api_url, @default_api_url) |> normalize_string()

    request_fun =
      Keyword.get(opts, :request_fun, fn request_opts ->
        BoundedResponse.request(request_opts, @max_response_bytes, decode_json: true)
      end)

    with :ok <- require_binary(app_id, :missing_github_app_id),
         {:ok, installation_id} <- positive_integer(Keyword.get(opts, :installation_id)),
         :ok <- require_binary(private_key_pem, :missing_github_app_private_key),
         {:ok, normalized_api_url} <- validate_api_url(api_url),
         :ok <- require_request_fun(request_fun) do
      {:ok,
       %__MODULE__{
         app_id: app_id,
         installation_id: installation_id,
         private_key_pem: private_key_pem,
         api_url: normalized_api_url,
         request_fun: request_fun
       }}
    end
  end

  @spec installation_token(t(), String.t(), pos_integer()) ::
          {:ok, InstallationToken.t()} | {:error, term()}
  def installation_token(%__MODULE__{} = client, repository_full_name, repository_id) do
    generate_installation_token(client, repository_full_name, repository_id, %{
      "contents" => "write",
      "pull_requests" => "write"
    })
  end

  @doc """
  Issues a repository-scoped token for a worker's Git transport only.

  The access mode is deliberately bounded to repository contents. Pull request,
  administration, deployment, and secret permissions are never included.
  """
  @spec repository_token(t(), String.t(), pos_integer(), :read | :write) ::
          {:ok, InstallationToken.t()} | {:error, term()}
  def repository_token(%__MODULE__{} = client, repository_full_name, repository_id, access)
      when access in [:read, :write] do
    generate_installation_token(client, repository_full_name, repository_id, %{
      "contents" => Atom.to_string(access)
    })
  end

  @doc """
  Issues the repository-scoped, read-only token used by the pull-request
  reconciler. It cannot read repository contents or modify pull requests.
  """
  @spec pull_request_tracking_token(t(), String.t(), pos_integer()) ::
          {:ok, InstallationToken.t()} | {:error, term()}
  def pull_request_tracking_token(%__MODULE__{} = client, repository_full_name, repository_id) do
    generate_installation_token(
      client,
      repository_full_name,
      repository_id,
      @tracking_permissions
    )
  end

  @doc """
  Resolves the current commit for one validated branch using a read-only token
  scoped to the requested repository.
  """
  @spec default_branch_head(t(), String.t(), pos_integer(), String.t()) ::
          {:ok, String.t()} | {:error, term()}
  def default_branch_head(%__MODULE__{} = client, repository_full_name, repository_id, branch)
      when is_binary(branch) do
    expected_ref = "refs/heads/#{branch}"

    with :ok <- validate_ref(branch),
         {:ok, {owner, repository}} <- split_repository(repository_full_name),
         {:ok, %{token: token}} <-
           repository_token(client, repository_full_name, repository_id, :read),
         {:ok, response} <-
           request(client,
             method: :get,
             path: repo_path(owner, repository, "/git/ref/heads/#{encode_segment(branch)}"),
             authorization: token
           ),
         {:ok, %{"ref" => ^expected_ref, "object" => %{"sha" => sha}}} <-
           expect_status(response, [200]),
         :ok <- validate_commit_sha(sha) do
      {:ok, String.downcase(sha)}
    else
      {:ok, _unexpected_body} -> {:error, :invalid_github_reference_response}
      {:error, reason} -> {:error, reason}
    end
  end

  def default_branch_head(%__MODULE__{}, _repository_full_name, _repository_id, _branch),
    do: {:error, :invalid_git_ref}

  @doc """
  Validates the full GitHub response returned after creating or reconciling a
  draft pull request and reduces it to a credential-free bounded projection.
  """
  @spec created_pull_request_snapshot(
          map(),
          String.t(),
          pos_integer(),
          String.t(),
          String.t(),
          String.t()
        ) :: {:ok, PullRequestSnapshot.t()} | {:error, term()}
  def created_pull_request_snapshot(
        response,
        repository_full_name,
        repository_id,
        expected_head_branch,
        expected_base_branch,
        expected_head_sha
      )
      when is_map(response) do
    with :ok <- validate_feature_branch(expected_head_branch),
         :ok <- validate_ref(expected_base_branch),
         :ok <- validate_commit_sha(expected_head_sha),
         {:ok, snapshot} <-
           decode_pull_request(
             response,
             repository_full_name,
             repository_id,
             response["number"],
             expected_head_branch,
             expected_base_branch
           ),
         true <- snapshot.draft and snapshot.state == :open,
         true <- snapshot.head_sha == String.downcase(expected_head_sha) do
      {:ok,
       %{
         snapshot
         | check_state: :unknown,
           review_state: :unknown,
           check_run_count: 0,
           status_context_count: 0,
           review_count: 0
       }}
    else
      false -> {:error, :github_pull_request_identity_mismatch}
      {:error, reason} -> {:error, reason}
    end
  end

  def created_pull_request_snapshot(
        _response,
        _repository_full_name,
        _repository_id,
        _expected_head_branch,
        _expected_base_branch,
        _expected_head_sha
      ),
      do: {:error, :invalid_github_pull_request_response}

  @doc """
  Reads exactly one known pull request and its check runs, combined commit
  statuses, and reviews. The operation is read-only and repository scoped.
  """
  @spec pull_request_status(
          t(),
          String.t(),
          pos_integer(),
          pos_integer(),
          String.t(),
          String.t()
        ) :: {:ok, PullRequestSnapshot.t()} | {:error, term()}
  def pull_request_status(
        %__MODULE__{} = client,
        repository_full_name,
        repository_id,
        number,
        expected_head_branch,
        expected_base_branch
      )
      when is_integer(number) and number > 0 do
    with {:ok, token} <-
           pull_request_tracking_token(client, repository_full_name, repository_id) do
      pull_request_status_with_token(
        client,
        token,
        repository_full_name,
        repository_id,
        number,
        expected_head_branch,
        expected_base_branch
      )
    end
  end

  def pull_request_status(
        %__MODULE__{},
        _repository_full_name,
        _repository_id,
        _number,
        _expected_head_branch,
        _expected_base_branch
      ),
      do: {:error, :invalid_github_pull_request_number}

  @doc """
  Reads one known pull request with a previously validated repository-scoped
  tracking token. This lets a bounded poll cycle mint only once per repository.
  """
  @spec pull_request_status_with_token(
          t(),
          InstallationToken.t(),
          String.t(),
          pos_integer(),
          pos_integer(),
          String.t(),
          String.t()
        ) :: {:ok, PullRequestSnapshot.t()} | {:error, term()}
  def pull_request_status_with_token(
        %__MODULE__{} = client,
        %InstallationToken{} = installation_token,
        repository_full_name,
        repository_id,
        number,
        expected_head_branch,
        expected_base_branch
      )
      when is_integer(number) and number > 0 do
    with :ok <- validate_tracking_token(installation_token, repository_full_name, repository_id),
         :ok <- validate_feature_branch(expected_head_branch),
         :ok <- validate_ref(expected_base_branch),
         {:ok, {owner, repository}} <- split_repository(repository_full_name),
         {:ok, pull_request_body} <-
           get_body(
             client,
             repo_path(owner, repository, "/pulls/#{number}"),
             installation_token.token
           ),
         {:ok, identity} <-
           decode_pull_request(
             pull_request_body,
             repository_full_name,
             repository_id,
             number,
             expected_head_branch,
             expected_base_branch
           ),
         {:ok, check_runs_body} <-
           get_body(
             client,
             repo_path(owner, repository, "/commits/#{identity.head_sha}/check-runs"),
             installation_token.token,
             %{per_page: 100, page: 1}
           ),
         {:ok, checks} <- decode_check_runs(check_runs_body, identity.head_sha),
         {:ok, statuses_body} <-
           get_body(
             client,
             repo_path(owner, repository, "/commits/#{identity.head_sha}/status"),
             installation_token.token,
             %{per_page: 100, page: 1}
           ),
         {:ok, statuses} <-
           decode_commit_statuses(
             statuses_body,
             identity.head_sha,
             repository_full_name,
             repository_id
           ),
         {:ok, reviews_body} <-
           get_body(
             client,
             repo_path(owner, repository, "/pulls/#{number}/reviews"),
             installation_token.token,
             %{per_page: 100, page: 1}
           ),
         {:ok, reviews} <-
           decode_reviews(reviews_body, identity.requested_review_count) do
      {:ok,
       %{
         identity
         | check_state: combine_check_states(checks, statuses),
           review_state: reviews.state,
           check_run_count: checks.count,
           status_context_count: statuses.count,
           review_count: reviews.count
       }}
    else
      {:error, reason} -> {:error, reason}
      _other -> {:error, :invalid_github_pull_request_response}
    end
  end

  def pull_request_status_with_token(
        %__MODULE__{},
        _installation_token,
        _repository_full_name,
        _repository_id,
        _number,
        _expected_head_branch,
        _expected_base_branch
      ),
      do: {:error, :invalid_github_pull_request_number}

  defp generate_installation_token(client, repository_full_name, repository_id, permissions) do
    with {:ok, _repository_parts} <- split_repository(repository_full_name),
         {:ok, repository_id} <- positive_repository_id(repository_id),
         {:ok, jwt} <- JWT.generate(client.app_id, client.private_key_pem),
         {:ok, response} <-
           request(client,
             method: :post,
             path: "/app/installations/#{client.installation_id}/access_tokens",
             authorization: jwt,
             json: %{
               "repository_ids" => [repository_id],
               "permissions" => permissions
             }
           ),
         {:ok, body} <- expect_status(response, [201]),
         {:ok, installation_token} <-
           decode_installation_token(body, repository_full_name, repository_id, permissions) do
      {:ok, installation_token}
    else
      {:error, reason} -> {:error, reason}
    end
  end

  @spec create_feature_branch(t(), String.t(), pos_integer(), String.t(), String.t()) ::
          {:ok, map()} | {:error, term()}
  def create_feature_branch(
        %__MODULE__{} = client,
        repository_full_name,
        repository_id,
        branch,
        base_branch
      ) do
    with :ok <- validate_feature_branch(branch),
         :ok <- validate_ref(base_branch),
         {:ok, {owner, repository}} <- split_repository(repository_full_name),
         {:ok, %{token: token}} <-
           installation_token(client, repository_full_name, repository_id),
         {:ok, base_response} <-
           request(client,
             method: :get,
             path: repo_path(owner, repository, "/git/ref/heads/#{encode_segment(base_branch)}"),
             authorization: token
           ),
         {:ok, %{"object" => %{"sha" => base_sha}}} when is_binary(base_sha) <-
           expect_status(base_response, [200]),
         {:ok, create_response} <-
           request(client,
             method: :post,
             path: repo_path(owner, repository, "/git/refs"),
             authorization: token,
             json: %{"ref" => "refs/heads/#{branch}", "sha" => base_sha}
           ) do
      case expect_status(create_response, [201]) do
        {:ok, body} ->
          {:ok, body}

        {:error, {:github_status, status, _body}} when status in [409, 422] ->
          reconcile_existing_branch(client, owner, repository, branch, token)

        {:error, reason} ->
          {:error, reason}
      end
    else
      {:ok, _unexpected_body} -> {:error, :invalid_github_reference_response}
      {:error, reason} -> {:error, reason}
    end
  end

  @spec create_or_update_draft_pull_request(t(), String.t(), pos_integer(), map(), String.t()) ::
          {:ok, map()} | {:error, term()}
  def create_or_update_draft_pull_request(
        %__MODULE__{} = client,
        repository_full_name,
        repository_id,
        attrs,
        expected_head_sha
      )
      when is_map(attrs) and is_binary(expected_head_sha) do
    branch = fetch_attr(attrs, :head)
    base = fetch_attr(attrs, :base)
    title = fetch_attr(attrs, :title)
    body = fetch_attr(attrs, :body)

    with :ok <- validate_feature_branch(branch),
         :ok <- validate_ref(base),
         :ok <- validate_nonblank(title, :title),
         :ok <- validate_nonblank(body, :body),
         :ok <- validate_commit_sha(expected_head_sha),
         {:ok, {owner, repository}} <- split_repository(repository_full_name),
         {:ok, %{token: token}} <-
           installation_token(client, repository_full_name, repository_id),
         {:ok, pull_requests} <-
           list_pull_requests_by_head(client, owner, repository, branch, token) do
      operation = %{
        client: client,
        owner: owner,
        repository: repository,
        repository_full_name: repository_full_name,
        repository_id: repository_id,
        token: token,
        attrs: %{
          "head" => branch,
          "base" => base,
          "title" => title,
          "body" => body
        },
        expected_head_sha: String.downcase(expected_head_sha)
      }

      upsert_draft_pull_request(operation, pull_requests)
    else
      {:error, reason} -> {:error, reason}
    end
  end

  defp upsert_draft_pull_request(operation, pull_requests) do
    case select_pull_request(pull_requests) do
      :none ->
        create_draft_pull_request(operation)

      {:ok, pull_request} ->
        update_draft_pull_request(operation, pull_request)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp create_draft_pull_request(operation) do
    with :ok <-
           verify_branch_head(operation),
         {:ok, response} <-
           request(operation.client,
             method: :post,
             path: repo_path(operation.owner, operation.repository, "/pulls"),
             authorization: operation.token,
             json: Map.put(operation.attrs, "draft", true)
           ) do
      case expect_status(response, [201]) do
        {:ok, body} ->
          {:ok, body}

        {:error, {:github_status, 422, _body} = create_error} ->
          reconcile_draft_pull_request(operation, create_error)

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  defp reconcile_draft_pull_request(operation, create_error) do
    with {:ok, pull_requests} <-
           list_pull_requests_by_head(
             operation.client,
             operation.owner,
             operation.repository,
             operation.attrs["head"],
             operation.token
           ) do
      case select_pull_request(pull_requests) do
        {:ok, pull_request} ->
          update_draft_pull_request(operation, pull_request)

        :none ->
          {:error, create_error}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  defp list_pull_requests_by_head(client, owner, repository, branch, token) do
    with {:ok, response} <-
           request(client,
             method: :get,
             path: repo_path(owner, repository, "/pulls"),
             authorization: token,
             params: %{state: "open", head: "#{owner}:#{branch}", per_page: 10}
           ) do
      case expect_status(response, [200]) do
        {:ok, pull_requests} when is_list(pull_requests) -> {:ok, pull_requests}
        {:ok, _unexpected_body} -> {:error, :invalid_github_pull_request_response}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  defp select_pull_request([]), do: :none

  defp select_pull_request(pull_requests) when is_list(pull_requests) do
    draft_pull_requests =
      Enum.filter(pull_requests, fn
        %{"number" => number, "draft" => true} when is_integer(number) -> true
        _pull_request -> false
      end)

    cond do
      length(draft_pull_requests) == 1 ->
        {:ok, hd(draft_pull_requests)}

      length(draft_pull_requests) > 1 ->
        {:error, :ambiguous_github_pull_request_response}

      Enum.any?(
        pull_requests,
        &match?(%{"number" => number, "draft" => false} when is_integer(number), &1)
      ) ->
        {:error, :pull_request_is_not_draft}

      true ->
        {:error, :invalid_github_pull_request_response}
    end
  end

  defp update_draft_pull_request(operation, pull_request) do
    with {:ok, number} <-
           validate_draft_pull_request_for_update(operation, pull_request),
         :ok <-
           verify_branch_head(operation),
         {:ok, response} <-
           request(operation.client,
             method: :patch,
             path: repo_path(operation.owner, operation.repository, "/pulls/#{number}"),
             authorization: operation.token,
             json: Map.take(operation.attrs, ["base", "title", "body"])
           ) do
      expect_status(response, [200])
    end
  end

  defp validate_draft_pull_request_for_update(
         operation,
         %{"number" => number, "draft" => true}
       )
       when is_integer(number) and number > 0 do
    with {:ok, response} <-
           request(operation.client,
             method: :get,
             path: repo_path(operation.owner, operation.repository, "/pulls/#{number}"),
             authorization: operation.token
           ),
         {:ok, body} <- expect_status(response, [200]),
         ^number <- body["number"],
         {:ok, _snapshot} <-
           created_pull_request_snapshot(
             body,
             operation.repository_full_name,
             operation.repository_id,
             operation.attrs["head"],
             operation.attrs["base"],
             operation.expected_head_sha
           ) do
      {:ok, number}
    else
      {:error, reason} -> {:error, reason}
      _other -> {:error, :github_pull_request_identity_mismatch}
    end
  end

  defp validate_draft_pull_request_for_update(_operation, _pull_request),
    do: {:error, :github_pull_request_identity_mismatch}

  defp verify_branch_head(operation) do
    expected_ref = "refs/heads/#{operation.attrs["head"]}"

    with {:ok, response} <-
           request(operation.client,
             method: :get,
             path:
               repo_path(
                 operation.owner,
                 operation.repository,
                 "/git/ref/heads/#{encode_segment(operation.attrs["head"])}"
               ),
             authorization: operation.token
           ),
         {:ok, %{"ref" => ^expected_ref, "object" => %{"sha" => actual_head_sha}}} <-
           expect_status(response, [200]),
         :ok <- validate_commit_sha(actual_head_sha),
         true <- String.downcase(actual_head_sha) == operation.expected_head_sha do
      :ok
    else
      false -> {:error, :github_branch_head_mismatch}
      {:ok, _unexpected_body} -> {:error, :invalid_github_reference_response}
      {:error, reason} -> {:error, reason}
    end
  end

  defp reconcile_existing_branch(client, owner, repository, branch, token) do
    expected_ref = "refs/heads/#{branch}"

    with {:ok, response} <-
           request(client,
             method: :get,
             path: repo_path(owner, repository, "/git/ref/heads/#{encode_segment(branch)}"),
             authorization: token
           ),
         {:ok, body = %{"ref" => ^expected_ref, "object" => %{"sha" => existing_sha}}}
         when is_binary(existing_sha) <- expect_status(response, [200]) do
      {:ok, body}
    else
      {:ok, _unexpected_body} -> {:error, :invalid_github_reference_response}
      {:error, reason} -> {:error, reason}
    end
  end

  defp get_body(client, path, token, params \\ nil) do
    opts = [method: :get, path: path, authorization: token]
    opts = if is_map(params), do: Keyword.put(opts, :params, params), else: opts

    with {:ok, response} <- request(client, opts) do
      expect_status(response, [200])
    end
  end

  defp decode_pull_request(
         body,
         repository_full_name,
         repository_id,
         expected_number,
         expected_head_branch,
         expected_base_branch
       )
       when is_map(body) and is_integer(expected_number) and expected_number > 0 do
    with ^expected_number <- body["number"],
         draft when is_boolean(draft) <- body["draft"],
         merged when is_boolean(merged) <- body["merged"],
         {:ok, state} <- normalize_pull_request_state(body["state"], merged),
         {:ok, url} <-
           validate_pull_request_url(body["html_url"], repository_full_name, expected_number),
         {:ok, head_sha} <-
           decode_pull_request_side(
             body["head"],
             repository_full_name,
             repository_id,
             expected_head_branch,
             :head
           ),
         {:ok, _base_sha} <-
           decode_pull_request_side(
             body["base"],
             repository_full_name,
             repository_id,
             expected_base_branch,
             :base
           ),
         {:ok, requested_review_count} <- requested_review_count(body) do
      {:ok,
       %PullRequestSnapshot{
         repository_id: repository_id,
         repository_full_name: repository_full_name,
         number: expected_number,
         url: url,
         head_branch: expected_head_branch,
         head_sha: head_sha,
         base_branch: expected_base_branch,
         draft: draft,
         state: state,
         check_state: :unknown,
         review_state: :unknown,
         check_run_count: 0,
         status_context_count: 0,
         review_count: 0,
         requested_review_count: requested_review_count
       }}
    else
      {:error, reason} -> {:error, reason}
      _other -> {:error, :github_pull_request_identity_mismatch}
    end
  end

  defp decode_pull_request(
         _body,
         _repository_full_name,
         _repository_id,
         _expected_number,
         _expected_head_branch,
         _expected_base_branch
       ),
       do: {:error, :invalid_github_pull_request_response}

  defp decode_pull_request_side(
         %{
           "ref" => expected_branch,
           "sha" => sha,
           "repo" => repository
         },
         repository_full_name,
         repository_id,
         expected_branch,
         _side
       ) do
    with :ok <- validate_commit_sha(sha),
         :ok <- validate_response_repository(repository, repository_full_name, repository_id) do
      {:ok, String.downcase(sha)}
    end
  end

  defp decode_pull_request_side(
         _body,
         _repository_full_name,
         _repository_id,
         _expected_branch,
         _side
       ),
       do: {:error, :github_pull_request_identity_mismatch}

  defp validate_response_repository(
         %{"id" => repository_id, "full_name" => returned_full_name},
         expected_full_name,
         repository_id
       )
       when is_binary(returned_full_name) do
    if String.downcase(returned_full_name) == String.downcase(expected_full_name),
      do: :ok,
      else: {:error, :github_repository_scope_mismatch}
  end

  defp validate_response_repository(_repository, _expected_full_name, _repository_id),
    do: {:error, :github_repository_scope_mismatch}

  defp normalize_pull_request_state(_state, true), do: {:ok, :merged}
  defp normalize_pull_request_state("open", false), do: {:ok, :open}
  defp normalize_pull_request_state("closed", false), do: {:ok, :closed}
  defp normalize_pull_request_state(_state, false), do: {:ok, :unknown}

  defp validate_pull_request_url(url, repository_full_name, number) when is_binary(url) do
    with {:ok, {expected_owner, expected_repository}} <- split_repository(repository_full_name),
         {:ok, {owner, repository}} <- pull_request_url_identity(url, number),
         true <- same_repository_name?(owner, expected_owner),
         true <- same_repository_name?(repository, expected_repository) do
      {:ok, "https://github.com/#{owner}/#{repository}/pull/#{number}"}
    else
      _error -> {:error, :invalid_github_pull_request_url}
    end
  end

  defp validate_pull_request_url(_url, _repository_full_name, _number),
    do: {:error, :invalid_github_pull_request_url}

  defp pull_request_url_identity(url, number) do
    case URI.parse(url) do
      %URI{
        scheme: "https",
        host: host,
        port: port,
        path: path,
        query: nil,
        fragment: nil,
        userinfo: nil
      }
      when is_binary(host) and port in [nil, 443] and is_binary(path) ->
        pull_request_path_identity(host, path, number)

      _uri ->
        {:error, :invalid_github_pull_request_url}
    end
  end

  defp pull_request_path_identity(host, path, number) do
    case String.split(path, "/", trim: true) do
      [owner, repository, "pull", returned_number] ->
        validate_pull_request_path_identity(
          host,
          path,
          owner,
          repository,
          returned_number,
          number
        )

      _segments ->
        {:error, :invalid_github_pull_request_url}
    end
  end

  defp validate_pull_request_path_identity(
         host,
         path,
         owner,
         repository,
         returned_number,
         number
       ) do
    if String.downcase(host) == "github.com" and returned_number == Integer.to_string(number) and
         not String.contains?(path, "%") do
      {:ok, {owner, repository}}
    else
      {:error, :invalid_github_pull_request_url}
    end
  end

  defp requested_review_count(body) do
    with {:ok, reviewers} <- bounded_identity_list(Map.get(body, "requested_reviewers", [])),
         {:ok, teams} <- bounded_identity_list(Map.get(body, "requested_teams", [])) do
      {:ok, length(reviewers) + length(teams)}
    end
  end

  defp bounded_identity_list(values) when is_list(values) and length(values) <= 100 do
    if Enum.all?(values, &valid_identity?/1),
      do: {:ok, values},
      else: {:error, :invalid_github_pull_request_response}
  end

  defp bounded_identity_list(_values), do: {:error, :invalid_github_pull_request_response}

  defp valid_identity?(%{"id" => id}) when is_integer(id) and id > 0, do: true
  defp valid_identity?(_identity), do: false

  defp decode_check_runs(%{"total_count" => total, "check_runs" => check_runs}, expected_sha)
       when is_integer(total) and total >= 0 and is_list(check_runs) and length(check_runs) <= 100 and
              total >= length(check_runs) do
    states = Enum.map(check_runs, &decode_check_run(&1, expected_sha))

    cond do
      Enum.any?(states, &match?({:error, _reason}, &1)) ->
        {:error, :invalid_github_check_runs_response}

      total == 0 ->
        {:ok, %{state: :unknown, count: 0, present: false}}

      total > length(check_runs) ->
        {:ok, %{state: :unknown, count: length(check_runs), present: true}}

      true ->
        {:ok,
         %{
           state: states |> Enum.map(fn {:ok, state} -> state end) |> combine_observed_states(),
           count: length(check_runs),
           present: true
         }}
    end
  end

  defp decode_check_runs(_body, _expected_sha),
    do: {:error, :invalid_github_check_runs_response}

  defp decode_check_run(%{"head_sha" => sha, "status" => status} = check_run, expected_sha) do
    with :ok <- validate_commit_sha(sha),
         true <- String.downcase(sha) == expected_sha do
      normalize_check_run_state(status, Map.get(check_run, "conclusion"))
    else
      _error -> {:error, :github_pull_request_identity_mismatch}
    end
  end

  defp decode_check_run(_check_run, _expected_sha),
    do: {:error, :invalid_github_check_runs_response}

  defp normalize_check_run_state(status, _conclusion)
       when status in ["queued", "in_progress", "waiting", "requested", "pending"],
       do: {:ok, :pending}

  defp normalize_check_run_state("completed", conclusion)
       when conclusion in ["success", "neutral", "skipped"],
       do: {:ok, :success}

  defp normalize_check_run_state("completed", conclusion)
       when conclusion in [
              "failure",
              "timed_out",
              "cancelled",
              "action_required",
              "startup_failure",
              "stale"
            ],
       do: {:ok, :failure}

  defp normalize_check_run_state("completed", _conclusion), do: {:ok, :unknown}
  defp normalize_check_run_state(_status, _conclusion), do: {:ok, :unknown}

  defp decode_commit_statuses(
         %{
           "sha" => sha,
           "state" => state,
           "total_count" => total,
           "statuses" => statuses,
           "repository" => repository
         },
         expected_sha,
         repository_full_name,
         repository_id
       )
       when is_integer(total) and total >= 0 and is_list(statuses) and length(statuses) <= 100 and
              total >= length(statuses) do
    case validate_commit_status_identity(
           sha,
           expected_sha,
           repository,
           repository_full_name,
           repository_id,
           statuses
         ) do
      :ok ->
        {:ok,
         %{
           state: normalize_commit_status_state(state, total, length(statuses)),
           count: length(statuses),
           present: total > 0
         }}

      _error ->
        {:error, :invalid_github_commit_status_response}
    end
  end

  defp decode_commit_statuses(
         _body,
         _expected_sha,
         _repository_full_name,
         _repository_id
       ),
       do: {:error, :invalid_github_commit_status_response}

  defp valid_commit_status?(%{"state" => state, "sha" => sha}, expected_sha)
       when state in ["pending", "success", "failure", "error"] do
    validate_commit_sha(sha) == :ok and String.downcase(sha) == expected_sha
  end

  defp valid_commit_status?(_status, _expected_sha), do: false

  defp validate_commit_status_identity(
         sha,
         expected_sha,
         repository,
         repository_full_name,
         repository_id,
         statuses
       ) do
    with :ok <- validate_commit_sha(sha),
         true <- String.downcase(sha) == expected_sha,
         :ok <- validate_response_repository(repository, repository_full_name, repository_id),
         true <- Enum.all?(statuses, &valid_commit_status?(&1, expected_sha)) do
      :ok
    end
  end

  defp normalize_commit_status_state(_state, 0, _returned_count), do: :unknown

  defp normalize_commit_status_state(_state, total, returned_count)
       when total > returned_count,
       do: :unknown

  defp normalize_commit_status_state("success", _total, _returned_count), do: :success
  defp normalize_commit_status_state("pending", _total, _returned_count), do: :pending

  defp normalize_commit_status_state(state, _total, _returned_count)
       when state in ["failure", "error"],
       do: :failure

  defp normalize_commit_status_state(_state, _total, _returned_count), do: :unknown

  defp decode_reviews(reviews, requested_count)
       when is_list(reviews) and length(reviews) <= 100 and is_integer(requested_count) and
              requested_count >= 0 do
    summarize_reviews(reviews, requested_count)
  end

  defp decode_reviews(_reviews, _requested_count),
    do: {:error, :invalid_github_pull_request_reviews_response}

  defp summarize_reviews(reviews, _requested_count) when length(reviews) == 100,
    do: {:ok, %{state: :unknown, count: 100}}

  defp summarize_reviews(reviews, requested_count) do
    with {:ok, by_reviewer} <- reduce_reviews(reviews) do
      state = by_reviewer |> Map.values() |> summarize_review_state(requested_count)
      {:ok, %{state: state, count: length(reviews)}}
    end
  end

  defp summarize_review_state(states, requested_count) do
    cond do
      :changes_requested in states -> :changes_requested
      requested_count > 0 or :pending in states -> :pending
      :approved in states -> :approved
      true -> :none
    end
  end

  defp reduce_reviews(reviews) do
    Enum.reduce_while(reviews, {:ok, %{}}, fn review, {:ok, by_reviewer} ->
      case decode_review(review) do
        {:ok, {_reviewer_id, :commented}} ->
          {:cont, {:ok, by_reviewer}}

        {:ok, {reviewer_id, :dismissed}} ->
          {:cont, {:ok, Map.delete(by_reviewer, reviewer_id)}}

        {:ok, {reviewer_id, state}} ->
          {:cont, {:ok, Map.put(by_reviewer, reviewer_id, state)}}

        {:error, reason} ->
          {:halt, {:error, reason}}
      end
    end)
  end

  defp decode_review(%{"id" => id, "state" => state, "user" => %{"id" => reviewer_id}})
       when is_integer(id) and id > 0 and is_integer(reviewer_id) and reviewer_id > 0 do
    case Map.fetch(@review_states, state) do
      {:ok, normalized_state} -> {:ok, {reviewer_id, normalized_state}}
      :error -> {:error, :invalid_github_pull_request_reviews_response}
    end
  end

  defp decode_review(_review), do: {:error, :invalid_github_pull_request_reviews_response}

  defp combine_observed_states(states) do
    cond do
      :failure in states -> :failure
      :pending in states -> :pending
      states != [] and Enum.all?(states, &(&1 == :success)) -> :success
      true -> :unknown
    end
  end

  defp combine_check_states(checks, statuses) do
    observed = Enum.filter([checks, statuses], & &1.present) |> Enum.map(& &1.state)
    combine_observed_states(observed)
  end

  defp request(client, opts) do
    {path, opts} = Keyword.pop!(opts, :path)
    {authorization, opts} = Keyword.pop!(opts, :authorization)

    headers = [
      {"accept", "application/vnd.github+json"},
      {"authorization", "Bearer #{authorization}"},
      {"x-github-api-version", @api_version}
    ]

    request_opts =
      opts
      |> Keyword.put(:url, client.api_url <> path)
      |> Keyword.put(:headers, headers)
      |> Keyword.put(:redirect, false)
      |> BoundedResponse.request_options()

    with :ok <- SystemState.provider_request_allowed() do
      case client.request_fun.(request_opts) do
        {:ok, response} -> {:ok, response}
        {:error, _reason} -> {:error, :github_request_failed}
        _other -> {:error, :github_request_failed}
      end
    end
  rescue
    _error -> {:error, :github_request_failed}
  end

  defp expect_status(%{status: status, body: body}, allowed_statuses) when is_integer(status) do
    if status in allowed_statuses do
      {:ok, body}
    else
      {:error, {:github_status, status, %{}}}
    end
  end

  defp expect_status(_response, _allowed_statuses), do: {:error, :invalid_github_response}

  defp validate_api_url(api_url) when is_binary(api_url) do
    case URI.parse(api_url) do
      %URI{
        scheme: "https",
        host: host,
        port: port,
        path: path,
        query: nil,
        fragment: nil,
        userinfo: nil
      }
      when is_binary(host) and port in [nil, 443] and path in [nil, "", "/"] ->
        if String.downcase(host) == "api.github.com" do
          {:ok, @default_api_url}
        else
          {:error, :invalid_github_api_url}
        end

      _uri ->
        {:error, :invalid_github_api_url}
    end
  end

  defp validate_api_url(_api_url), do: {:error, :invalid_github_api_url}

  defp split_repository(repository_full_name) when is_binary(repository_full_name) do
    case String.split(repository_full_name, "/", parts: 2) do
      [owner, repository] ->
        if Regex.match?(@safe_repository_segment, owner) and
             Regex.match?(@safe_repository_segment, repository) do
          {:ok, {owner, repository}}
        else
          {:error, :invalid_github_repository}
        end

      _parts ->
        {:error, :invalid_github_repository}
    end
  end

  defp split_repository(_repository_full_name), do: {:error, :invalid_github_repository}

  defp validate_feature_branch(branch) when is_binary(branch) do
    if Regex.match?(@safe_branch, branch) and not String.contains?(branch, "..") and
         not String.ends_with?(branch, "/") do
      :ok
    else
      {:error, :invalid_feature_branch}
    end
  end

  defp validate_feature_branch(_branch), do: {:error, :invalid_feature_branch}

  defp validate_ref(ref) when is_binary(ref) do
    if Regex.match?(@safe_ref, ref) and not String.contains?(ref, ["..", "@{"]) and
         not String.ends_with?(ref, ["/", ".", ".lock"]) do
      :ok
    else
      {:error, :invalid_git_ref}
    end
  end

  defp validate_ref(_ref), do: {:error, :invalid_git_ref}

  defp validate_commit_sha(sha) when is_binary(sha) do
    if Regex.match?(~r/\A(?:[a-fA-F0-9]{40}|[a-fA-F0-9]{64})\z/, sha) do
      :ok
    else
      {:error, :invalid_github_commit_sha}
    end
  end

  defp validate_commit_sha(_sha), do: {:error, :invalid_github_commit_sha}

  defp decode_installation_token(
         %{
           "token" => token,
           "expires_at" => expires_at,
           "permissions" => returned_permissions,
           "repository_selection" => "selected",
           "repositories" => [repository]
         },
         repository_full_name,
         expected_repository_id,
         requested_permissions
       ) do
    with :ok <- validate_installation_token_value(token),
         :ok <- validate_installation_token_expiry(expires_at),
         :ok <-
           validate_token_repository(
             repository,
             repository_full_name,
             expected_repository_id
           ),
         :ok <- validate_token_permissions(returned_permissions, requested_permissions) do
      {:ok,
       %InstallationToken{
         token: token,
         expires_at: expires_at,
         repository_id: expected_repository_id,
         repository_full_name: repository_full_name,
         permissions: returned_permissions
       }}
    end
  end

  defp decode_installation_token(
         _body,
         _repository_full_name,
         _expected_repository_id,
         _requested_permissions
       ),
       do: {:error, :invalid_github_installation_token_response}

  defp validate_installation_token_value(token)
       when is_binary(token) and byte_size(token) in 20..4_096,
       do: :ok

  defp validate_installation_token_value(_token),
    do: {:error, :invalid_github_installation_token_response}

  defp validate_installation_token_expiry(expires_at) when is_binary(expires_at) do
    case DateTime.from_iso8601(expires_at) do
      {:ok, _datetime, 0} -> :ok
      _error -> {:error, :invalid_github_installation_token_response}
    end
  end

  defp validate_installation_token_expiry(_expires_at),
    do: {:error, :invalid_github_installation_token_response}

  defp validate_tracking_token(
         %InstallationToken{
           token: token,
           expires_at: expires_at,
           repository_id: repository_id,
           repository_full_name: returned_full_name,
           permissions: permissions
         },
         expected_full_name,
         repository_id
       ) do
    with :ok <- validate_installation_token_value(token),
         :ok <- validate_tracking_token_expiry(expires_at),
         true <- same_repository_name?(returned_full_name, expected_full_name),
         :ok <- validate_token_permissions(permissions, @tracking_permissions) do
      :ok
    else
      _error -> {:error, :invalid_github_tracking_token}
    end
  end

  defp validate_tracking_token(_token, _expected_full_name, _repository_id),
    do: {:error, :invalid_github_tracking_token}

  defp validate_tracking_token_expiry(expires_at) when is_binary(expires_at) do
    with {:ok, expires_at, 0} <- DateTime.from_iso8601(expires_at),
         :gt <- DateTime.compare(expires_at, DateTime.add(DateTime.utc_now(), 60, :second)) do
      :ok
    else
      _error -> {:error, :invalid_github_tracking_token}
    end
  end

  defp validate_tracking_token_expiry(_expires_at),
    do: {:error, :invalid_github_tracking_token}

  defp same_repository_name?(left, right) when is_binary(left) and is_binary(right),
    do: String.downcase(left) == String.downcase(right)

  defp same_repository_name?(_left, _right), do: false

  defp validate_token_repository(
         %{"id" => repository_id, "full_name" => returned_full_name},
         expected_full_name,
         expected_repository_id
       )
       when is_integer(repository_id) and repository_id > 0 and
              is_integer(expected_repository_id) and expected_repository_id > 0 and
              is_binary(returned_full_name) do
    if repository_id == expected_repository_id and
         String.downcase(returned_full_name) == String.downcase(expected_full_name) do
      :ok
    else
      {:error, :github_repository_scope_mismatch}
    end
  end

  defp validate_token_repository(_repository, _expected_full_name, _expected_repository_id),
    do: {:error, :invalid_github_installation_token_response}

  defp validate_token_permissions(returned_permissions, requested_permissions)
       when is_map(returned_permissions) and is_map(requested_permissions) do
    allowed_permissions = Map.put(requested_permissions, "metadata", "read")

    requested_match? =
      Enum.all?(requested_permissions, fn {permission, access} ->
        Map.get(returned_permissions, permission) == access
      end)

    no_extra_permissions? =
      Enum.all?(returned_permissions, fn {permission, access} ->
        Map.get(allowed_permissions, permission) == access
      end)

    if requested_match? and no_extra_permissions? do
      :ok
    else
      {:error, :github_permission_scope_mismatch}
    end
  end

  defp validate_token_permissions(_returned_permissions, _requested_permissions),
    do: {:error, :invalid_github_installation_token_response}

  defp validate_nonblank(value, field) when is_binary(value) do
    trimmed = String.trim(value)

    if trimmed == "" or byte_size(trimmed) > pull_request_field_limit(field) do
      {:error, {:invalid_pull_request_field, field}}
    else
      :ok
    end
  end

  defp validate_nonblank(_value, field), do: {:error, {:invalid_pull_request_field, field}}

  defp pull_request_field_limit(:title), do: 256
  defp pull_request_field_limit(:body), do: 60_000

  defp repo_path(owner, repository, suffix) do
    "/repos/#{encode_segment(owner)}/#{encode_segment(repository)}#{suffix}"
  end

  defp encode_segment(segment), do: URI.encode(segment, &URI.char_unreserved?/1)

  defp positive_integer(value) when is_integer(value) and value > 0, do: {:ok, value}

  defp positive_integer(value) when is_binary(value) do
    case Integer.parse(value) do
      {parsed, ""} when parsed > 0 -> {:ok, parsed}
      _other -> {:error, :invalid_github_installation_id}
    end
  end

  defp positive_integer(_value), do: {:error, :invalid_github_installation_id}

  defp positive_repository_id(value) when is_integer(value) and value > 0, do: {:ok, value}
  defp positive_repository_id(_value), do: {:error, :invalid_github_repository_id}

  defp fetch_attr(attrs, key), do: Map.get(attrs, key) || Map.get(attrs, Atom.to_string(key))

  defp normalize_string(value) when is_integer(value), do: Integer.to_string(value)
  defp normalize_string(value) when is_binary(value), do: value |> String.trim() |> blank_to_nil()
  defp normalize_string(_value), do: nil

  defp blank_to_nil(""), do: nil
  defp blank_to_nil(value), do: value

  defp require_binary(value, _error) when is_binary(value), do: :ok
  defp require_binary(_value, error), do: {:error, error}

  defp require_request_fun(value) when is_function(value, 1), do: :ok
  defp require_request_fun(_value), do: {:error, :invalid_request_fun}
end
