defmodule SymphonyElixir.Slack.Client do
  @moduledoc """
  Outbound-only Slack notification client.

  The webhook URL is an in-memory secret and is never returned in errors or
  persisted in an outbox payload.
  """

  @allowed_events [
    :approval_requested,
    :job_blocked,
    :job_failed,
    :draft_pr_ready,
    :pr_checks_failed,
    :pr_checks_succeeded
  ]
  @allowed_webhook_hosts ["hooks.slack.com", "hooks.slack-gov.com"]

  alias SymphonyElixir.ControlPlane.SystemState
  alias SymphonyElixir.Integrations.BoundedResponse

  @max_response_bytes 64 * 1_024

  @type event_type ::
          :approval_requested
          | :job_blocked
          | :job_failed
          | :draft_pr_ready
          | :pr_checks_failed
          | :pr_checks_succeeded
  @type request_fun :: (keyword() -> {:ok, map()} | {:error, term()})
  @type t :: %__MODULE__{webhook_url: String.t(), request_fun: request_fun()}

  @derive {Inspect, only: []}
  defstruct [:webhook_url, :request_fun]

  @spec new(String.t(), keyword()) :: {:ok, t()} | {:error, :invalid_slack_webhook_url | :invalid_request_fun}
  def new(webhook_url, opts \\ []) do
    request_fun =
      Keyword.get(opts, :request_fun, fn request_opts ->
        BoundedResponse.request(request_opts, @max_response_bytes)
      end)

    with {:ok, normalized_url} <- validate_webhook_url(webhook_url),
         true <- is_function(request_fun, 1) do
      {:ok, %__MODULE__{webhook_url: normalized_url, request_fun: request_fun}}
    else
      false -> {:error, :invalid_request_fun}
      {:error, reason} -> {:error, reason}
    end
  end

  @spec deliver(t(), event_type(), map()) :: :ok | {:error, term()}
  def deliver(%__MODULE__{} = client, event_type, attrs) when event_type in @allowed_events and is_map(attrs) do
    with {:ok, payload} <- payload(event_type, attrs),
         {:ok, response} <- request(client, payload) do
      case response do
        %{status: status} when status in 200..299 -> :ok
        %{status: status} when is_integer(status) -> {:error, {:slack_status, status}}
        _other -> {:error, :invalid_slack_response}
      end
    end
  end

  def deliver(%__MODULE__{}, _event_type, _attrs), do: {:error, :unsupported_slack_event}

  defp request(client, payload) do
    request_opts =
      [
        method: :post,
        url: client.webhook_url,
        redirect: false,
        headers: [{"content-type", "application/json"}],
        json: payload
      ]
      |> BoundedResponse.request_options()

    with :ok <- SystemState.provider_request_allowed() do
      case client.request_fun.(request_opts) do
        {:ok, response} -> {:ok, response}
        {:error, _reason} -> {:error, :slack_request_failed}
        _other -> {:error, :slack_request_failed}
      end
    end
  rescue
    _error -> {:error, :slack_request_failed}
  end

  defp payload(event_type, attrs) do
    with {:ok, title} <- required_text(attrs, :title),
         {:ok, summary} <- required_text(attrs, :summary),
         {:ok, dashboard_url} <- optional_url(attrs, :dashboard_url),
         {:ok, resource_url} <- optional_url(attrs, :resource_url),
         {:ok, delivery_id} <- optional_delivery_id(attrs) do
      context =
        [
          if(dashboard_url, do: "<#{dashboard_url}|Open dashboard>"),
          if(resource_url, do: "<#{resource_url}|Open related item>"),
          if(delivery_id, do: "Delivery ID: `#{delivery_id}`")
        ]
        |> Enum.reject(&is_nil/1)
        |> Enum.join("  •  ")

      text = plain_text("#{event_label(event_type)}: #{title} — #{summary}")

      blocks = [
        %{
          "type" => "section",
          "text" => %{"type" => "mrkdwn", "text" => "*#{escape(title)}*\n#{escape(summary)}"}
        }
      ]

      blocks =
        if context == "",
          do: blocks,
          else: blocks ++ [%{"type" => "context", "elements" => [%{"type" => "mrkdwn", "text" => context}]}]

      {:ok, %{"text" => text, "blocks" => blocks}}
    end
  end

  defp event_label(:approval_requested), do: "Approval requested"
  defp event_label(:job_blocked), do: "Job blocked"
  defp event_label(:job_failed), do: "Job failed"
  defp event_label(:draft_pr_ready), do: "Draft PR ready"
  defp event_label(:pr_checks_failed), do: "PR checks failed"
  defp event_label(:pr_checks_succeeded), do: "PR checks passed"

  defp required_text(attrs, key) do
    case Map.get(attrs, key) || Map.get(attrs, Atom.to_string(key)) do
      value when is_binary(value) ->
        case String.trim(value) do
          "" -> {:error, {:missing_slack_field, key}}
          trimmed -> {:ok, String.slice(trimmed, 0, 1_200)}
        end

      _value ->
        {:error, {:missing_slack_field, key}}
    end
  end

  defp optional_url(attrs, key) do
    case Map.get(attrs, key) || Map.get(attrs, Atom.to_string(key)) do
      nil -> {:ok, nil}
      "" -> {:ok, nil}
      value when is_binary(value) -> validate_link(value, key)
      _value -> {:error, {:invalid_slack_url, key}}
    end
  end

  defp optional_delivery_id(attrs) do
    case Map.get(attrs, :delivery_id) || Map.get(attrs, "delivery_id") do
      nil ->
        {:ok, nil}

      value when is_binary(value) ->
        value = String.trim(value)

        if String.match?(value, ~r/\A[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}\z/),
          do: {:ok, value},
          else: {:error, :invalid_slack_delivery_id}

      _value ->
        {:error, :invalid_slack_delivery_id}
    end
  end

  defp validate_link(value, key) do
    if String.match?(value, ~r/[\s\x00-\x1f<>|]/) do
      {:error, {:invalid_slack_url, key}}
    else
      do_validate_link(value, key)
    end
  end

  defp do_validate_link(value, key) do
    case URI.parse(value) do
      %URI{scheme: scheme, host: host, userinfo: nil} when scheme in ["http", "https"] and is_binary(host) and host != "" ->
        {:ok, value}

      _uri ->
        {:error, {:invalid_slack_url, key}}
    end
  end

  defp validate_webhook_url(webhook_url) when is_binary(webhook_url) do
    case URI.parse(String.trim(webhook_url)) do
      %URI{scheme: "https", host: host, path: path, query: nil, fragment: nil, userinfo: nil} = uri
      when is_binary(host) and is_binary(path) ->
        if String.downcase(host) in @allowed_webhook_hosts and
             String.match?(path, ~r{^/services/[A-Za-z0-9_-]+/[A-Za-z0-9_-]+/[A-Za-z0-9_-]+$}) do
          {:ok, URI.to_string(uri)}
        else
          {:error, :invalid_slack_webhook_url}
        end

      _uri ->
        {:error, :invalid_slack_webhook_url}
    end
  end

  defp validate_webhook_url(_webhook_url), do: {:error, :invalid_slack_webhook_url}

  defp escape(text) do
    text
    |> String.replace("&", "&amp;")
    |> String.replace("<", "&lt;")
    |> String.replace(">", "&gt;")
    |> String.replace(~r/@(channel|everyone|here)/i, "@​\\1")
  end

  defp plain_text(text) do
    text
    |> escape()
    |> String.replace(~r/@(channel|everyone|here)/i, "@​\\1")
  end
end
