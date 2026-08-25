defmodule SymphonyElixir.Linear.ControlPlaneClient do
  @moduledoc """
  Bounded Linear client for control-plane polling and comments.

  Only fixed GraphQL documents are exposed. The client never returns GraphQL
  error details or response bodies, and its credential is redacted from
  inspection.
  """

  @endpoint "https://api.linear.app/graphql"
  @issue_title_max_bytes 1_000
  @issue_url_max_bytes 2_048
  @comment_limit 10_000
  @default_page_size 50
  @default_max_pages 10
  @maximum_page_size 100
  @maximum_pages 20
  @relation_page_size 50

  alias SymphonyElixir.ControlPlane.SystemState
  alias SymphonyElixir.Integrations.BoundedResponse

  @max_response_bytes 4 * 1_024 * 1_024

  @type request_fun :: (keyword() -> {:ok, map()} | {:error, term()})
  @type issue :: %{
          required(:id) => String.t(),
          required(:identifier) => String.t(),
          required(:title) => String.t(),
          required(:description) => String.t() | nil,
          required(:priority) => non_neg_integer(),
          required(:state) => map(),
          required(:url) => String.t() | nil,
          required(:branch_name) => String.t() | nil,
          required(:labels) => [String.t()],
          required(:blockers) => [map()],
          required(:project) => map(),
          required(:assignee) => map() | nil,
          required(:created_at) => String.t() | nil,
          required(:updated_at) => String.t() | nil
        }
  @type t :: %__MODULE__{api_key: String.t(), request_fun: request_fun()}

  @derive {Inspect, only: []}
  defstruct [:api_key, :request_fun]

  @issues_query """
  query SymphonyControlPlaneIssues($projectSlug: String!, $first: Int!, $after: String, $relationFirst: Int!) {
    issues(filter: {project: {slugId: {eq: $projectSlug}}}, first: $first, after: $after) {
      nodes {
        id
        identifier
        title
        description
        priority
        url
        branchName
        createdAt
        updatedAt
        project { id name }
        state { id name type }
        assignee { id name }
        labels { nodes { id name } }
        inverseRelations(first: $relationFirst) {
          nodes {
            type
            issue {
              id
              identifier
              project { id name }
              state { id name type }
            }
          }
          pageInfo { hasNextPage }
        }
      }
      pageInfo { hasNextPage endCursor }
    }
  }
  """

  @comment_mutation """
  mutation SymphonyCommentCreate($input: CommentCreateInput!) {
    commentCreate(input: $input) {
      success
      comment { id }
    }
  }
  """

  @spec new(String.t(), keyword()) :: {:ok, t()} | {:error, :invalid_linear_api_key | :invalid_request_fun}
  def new(api_key, opts \\ []) do
    request_fun =
      Keyword.get(opts, :request_fun, fn request_opts ->
        BoundedResponse.request(request_opts, @max_response_bytes, decode_json: true)
      end)

    cond do
      not is_binary(api_key) or byte_size(String.trim(api_key)) < 16 -> {:error, :invalid_linear_api_key}
      not is_function(request_fun, 1) -> {:error, :invalid_request_fun}
      true -> {:ok, %__MODULE__{api_key: String.trim(api_key), request_fun: request_fun}}
    end
  end

  @spec fetch_project_issues(t(), String.t(), keyword()) :: {:ok, [issue()]} | {:error, term()}
  def fetch_project_issues(%__MODULE__{} = client, project_slug, opts \\ []) do
    with {:ok, project_slug} <- bounded_string(project_slug, 1, 128, :invalid_linear_project_slug),
         {:ok, page_size} <- bounded_integer(Keyword.get(opts, :page_size, @default_page_size), 1, @maximum_page_size),
         {:ok, max_pages} <- bounded_integer(Keyword.get(opts, :max_pages, @default_max_pages), 1, @maximum_pages) do
      fetch_issue_pages(client, project_slug, page_size, max_pages, nil, 1, %{})
    end
  end

  @spec create_comment(t(), String.t(), String.t()) :: {:ok, String.t()} | {:error, term()}
  def create_comment(%__MODULE__{} = client, issue_id, body)
      when is_binary(issue_id) and is_binary(body) do
    normalized_body = body |> String.trim() |> String.slice(0, @comment_limit)

    with {:ok, normalized_issue_id} <- bounded_string(issue_id, 1, 128, :invalid_linear_comment),
         true <- normalized_body != "" do
      with {:ok, response} <-
             request_graphql(client, "SymphonyCommentCreate", @comment_mutation, %{
               "input" => %{"issueId" => normalized_issue_id, "body" => normalized_body}
             }),
           %{
             "data" => %{
               "commentCreate" => %{"success" => true, "comment" => %{"id" => comment_id}}
             }
           }
           when is_binary(comment_id) <- response do
        {:ok, comment_id}
      else
        {:error, reason} -> {:error, reason}
        _response -> {:error, :invalid_linear_response}
      end
    else
      _invalid -> {:error, :invalid_linear_comment}
    end
  end

  def create_comment(%__MODULE__{}, _issue_id, _body), do: {:error, :invalid_linear_comment}

  defp fetch_issue_pages(client, project_slug, page_size, max_pages, cursor, page_number, issues_by_id) do
    variables = %{
      "projectSlug" => project_slug,
      "first" => page_size,
      "after" => cursor,
      "relationFirst" => @relation_page_size
    }

    with {:ok, response} <- request_graphql(client, "SymphonyControlPlaneIssues", @issues_query, variables),
         {:ok, issues, page_info} <- decode_issue_page(response),
         {:ok, merged} <- merge_issues(issues_by_id, issues) do
      case next_cursor(page_info) do
        :done ->
          {:ok, merged |> Map.values() |> Enum.sort_by(& &1.identifier)}

        {:ok, next_cursor} when page_number < max_pages ->
          fetch_issue_pages(client, project_slug, page_size, max_pages, next_cursor, page_number + 1, merged)

        {:ok, _next_cursor} ->
          {:error, :linear_page_limit_exceeded}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  defp request_graphql(client, operation_name, query, variables) do
    opts =
      [
        method: :post,
        url: @endpoint,
        redirect: false,
        headers: [
          {"authorization", client.api_key},
          {"content-type", "application/json"}
        ],
        json: %{
          "operationName" => operation_name,
          "query" => query,
          "variables" => variables
        }
      ]
      |> BoundedResponse.request_options()

    with :ok <- SystemState.provider_request_allowed() do
      case client.request_fun.(opts) do
        {:ok, %{status: 200, body: %{"errors" => errors}}}
        when is_list(errors) and errors != [] ->
          {:error, :linear_graphql_error}

        {:ok, %{status: 200, body: %{"data" => data} = body}} when is_map(data) ->
          {:ok, body}

        {:ok, %{status: status}} when is_integer(status) ->
          {:error, {:linear_status, status}}

        {:ok, _response} ->
          {:error, :invalid_linear_response}

        {:error, _reason} ->
          {:error, :linear_request_failed}

        _other ->
          {:error, :linear_request_failed}
      end
    end
  rescue
    _error -> {:error, :linear_request_failed}
  end

  defp decode_issue_page(%{
         "data" => %{
           "issues" => %{
             "nodes" => nodes,
             "pageInfo" => %{"hasNextPage" => has_next_page, "endCursor" => end_cursor}
           }
         }
       })
       when is_list(nodes) and length(nodes) <= @maximum_page_size and is_boolean(has_next_page) do
    with {:ok, issues} <- normalize_issues(nodes) do
      {:ok, issues, %{has_next_page: has_next_page, end_cursor: end_cursor}}
    end
  end

  defp decode_issue_page(_response), do: {:error, :invalid_linear_response}

  defp normalize_issues(nodes) do
    Enum.reduce_while(nodes, {:ok, []}, fn node, {:ok, issues} ->
      case normalize_issue(node) do
        {:ok, issue} -> {:cont, {:ok, [issue | issues]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, issues} -> {:ok, Enum.reverse(issues)}
      error -> error
    end
  end

  defp normalize_issue(issue) when is_map(issue) do
    with {:ok, id} <- bounded_string(issue["id"], 1, 128, :invalid_linear_issue),
         {:ok, identifier} <- bounded_string(issue["identifier"], 1, 128, :invalid_linear_issue),
         {:ok, title} <-
           bounded_string(issue["title"], 1, @issue_title_max_bytes, :invalid_linear_issue),
         {:ok, description} <- optional_string(issue["description"], 100_000),
         {:ok, state} <- normalize_state(issue["state"]),
         {:ok, labels} <- normalize_labels(issue["labels"]),
         {:ok, blockers} <- normalize_blockers(issue["inverseRelations"]),
         {:ok, project} <- normalize_project(issue["project"]),
         {:ok, assignee} <- normalize_assignee(issue["assignee"]),
         {:ok, url} <- optional_linear_url(issue["url"]),
         {:ok, branch_name} <- optional_string(issue["branchName"], 240),
         {:ok, created_at} <- optional_datetime(issue["createdAt"]),
         {:ok, updated_at} <- optional_datetime(issue["updatedAt"]) do
      {:ok,
       %{
         id: id,
         identifier: identifier,
         title: title,
         description: description,
         priority: normalize_priority(issue["priority"]),
         state: state,
         url: url,
         branch_name: branch_name,
         labels: labels,
         blockers: blockers,
         project: project,
         assignee: assignee,
         created_at: created_at,
         updated_at: updated_at
       }}
    else
      {:error, :linear_relation_limit_exceeded} = error -> error
      {:error, _reason} -> {:error, :invalid_linear_issue}
    end
  end

  defp normalize_issue(_issue), do: {:error, :invalid_linear_issue}

  defp normalize_state(%{} = state) do
    with {:ok, name} <- bounded_string(state["name"], 1, 255, :invalid_linear_issue),
         {:ok, id} <- optional_string(state["id"], 128),
         {:ok, type} <- optional_string(state["type"], 64) do
      {:ok, compact_map(%{"id" => id, "name" => name, "type" => type})}
    end
  end

  defp normalize_state(_state), do: {:error, :invalid_linear_issue}

  defp normalize_project(%{} = project) do
    with {:ok, id} <- optional_string(project["id"], 128),
         {:ok, name} <- optional_string(project["name"], 255) do
      {:ok, compact_map(%{"id" => id, "name" => name})}
    end
  end

  defp normalize_project(nil), do: {:ok, %{}}
  defp normalize_project(_project), do: {:error, :invalid_linear_issue}

  defp normalize_assignee(%{} = assignee) do
    with {:ok, id} <- optional_string(assignee["id"], 128),
         {:ok, name} <- optional_string(assignee["name"], 255) do
      {:ok, compact_map(%{"id" => id, "name" => name})}
    end
  end

  defp normalize_assignee(nil), do: {:ok, nil}
  defp normalize_assignee(_assignee), do: {:error, :invalid_linear_issue}

  defp normalize_labels(%{"nodes" => nodes}) when is_list(nodes) and length(nodes) <= 100 do
    nodes
    |> Enum.reduce_while({:ok, []}, fn
      %{"name" => name}, {:ok, labels} ->
        case bounded_string(name, 1, 255, :invalid_linear_issue) do
          {:ok, normalized} -> {:cont, {:ok, [normalize_name(normalized) | labels]}}
          {:error, reason} -> {:halt, {:error, reason}}
        end

      _node, _acc ->
        {:halt, {:error, :invalid_linear_issue}}
    end)
    |> case do
      {:ok, labels} -> {:ok, labels |> Enum.reverse() |> Enum.uniq()}
      error -> error
    end
  end

  defp normalize_labels(nil), do: {:ok, []}
  defp normalize_labels(_labels), do: {:error, :invalid_linear_issue}

  defp normalize_blockers(%{"nodes" => nodes, "pageInfo" => %{"hasNextPage" => false}})
       when is_list(nodes) and length(nodes) <= @relation_page_size do
    Enum.reduce_while(nodes, {:ok, []}, fn relation, {:ok, blockers} ->
      case normalize_blocker(relation) do
        {:ok, nil} -> {:cont, {:ok, blockers}}
        {:ok, blocker} -> {:cont, {:ok, [blocker | blockers]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, blockers} -> {:ok, Enum.reverse(blockers)}
      error -> error
    end
  end

  defp normalize_blockers(%{"pageInfo" => %{"hasNextPage" => true}}),
    do: {:error, :linear_relation_limit_exceeded}

  defp normalize_blockers(nil), do: {:ok, []}
  defp normalize_blockers(_relations), do: {:error, :invalid_linear_issue}

  defp normalize_blocker(%{"type" => type, "issue" => issue}) when is_binary(type) and is_map(issue) do
    if normalize_name(type) == "blocks" do
      with {:ok, id} <- bounded_string(issue["id"], 1, 128, :invalid_linear_issue),
           {:ok, identifier} <- bounded_string(issue["identifier"], 1, 128, :invalid_linear_issue),
           {:ok, state} <- normalize_state(issue["state"]),
           {:ok, project} <- normalize_project(issue["project"]) do
        {:ok, %{"id" => id, "identifier" => identifier, "state" => state, "project" => project}}
      end
    else
      {:ok, nil}
    end
  end

  defp normalize_blocker(_relation), do: {:error, :invalid_linear_issue}

  defp merge_issues(issues_by_id, issues) do
    merged = Enum.reduce(issues, issues_by_id, &Map.put(&2, &1.id, &1))
    {:ok, merged}
  end

  defp next_cursor(%{has_next_page: false}), do: :done

  defp next_cursor(%{has_next_page: true, end_cursor: cursor}) do
    bounded_string(cursor, 1, 512, :invalid_linear_cursor)
  end

  defp bounded_integer(value, minimum, maximum)
       when is_integer(value) and value >= minimum and value <= maximum,
       do: {:ok, value}

  defp bounded_integer(_value, _minimum, _maximum), do: {:error, :invalid_linear_pagination}

  defp bounded_string(value, minimum, maximum, error) when is_binary(value) do
    normalized = String.trim(value)

    if byte_size(normalized) >= minimum and byte_size(normalized) <= maximum do
      {:ok, normalized}
    else
      {:error, error}
    end
  end

  defp bounded_string(_value, _minimum, _maximum, error), do: {:error, error}

  defp optional_string(nil, _maximum), do: {:ok, nil}

  defp optional_string(value, maximum) do
    case bounded_string(value, 1, maximum, :invalid_linear_issue) do
      {:ok, normalized} -> {:ok, normalized}
      {:error, _reason} -> {:error, :invalid_linear_issue}
    end
  end

  defp optional_datetime(nil), do: {:ok, nil}

  defp optional_datetime(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, _datetime, _offset} -> {:ok, value}
      _error -> {:error, :invalid_linear_issue}
    end
  end

  defp optional_datetime(_value), do: {:error, :invalid_linear_issue}

  defp optional_linear_url(nil), do: {:ok, nil}

  defp optional_linear_url(value)
       when is_binary(value) and byte_size(value) <= @issue_url_max_bytes do
    case URI.parse(value) do
      %URI{scheme: "https", host: host, port: port, userinfo: nil, fragment: nil}
      when is_binary(host) and port in [nil, 443] ->
        normalized_host = String.downcase(host)

        if normalized_host == "linear.app" or String.ends_with?(normalized_host, ".linear.app") do
          {:ok, value}
        else
          {:error, :invalid_linear_issue}
        end

      _uri ->
        {:error, :invalid_linear_issue}
    end
  end

  defp optional_linear_url(_value), do: {:error, :invalid_linear_issue}

  defp normalize_priority(value) when is_integer(value) and value in 0..4, do: value
  defp normalize_priority(_value), do: 0

  defp normalize_name(value), do: value |> String.trim() |> String.downcase()

  defp compact_map(map), do: Map.reject(map, fn {_key, value} -> is_nil(value) end)
end
