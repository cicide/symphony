defmodule SymphonyElixir.Integrations.BoundedResponse do
  @moduledoc """
  Streams provider responses into a bounded in-memory buffer.

  The transport never requests compression or automatically decodes a body.
  Content length is validated before the first chunk is retained, and the same
  cap is enforced while streaming when no trustworthy length is available.
  """

  @request_timeout_ms 30_000
  @receive_timeout_ms 30_000
  @connect_timeout_ms 30_000
  @state_key :symphony_bounded_response_state
  @rejected :bounded_response_rejected
  @request_failed :bounded_response_request_failed
  @invalid_json :bounded_response_invalid_json

  @type decode_option :: {:decode_json, boolean()}

  @spec request_options(keyword()) :: keyword()
  def request_options(opts) when is_list(opts) do
    opts
    |> Keyword.put(:compressed, false)
    |> Keyword.put(:decode_body, false)
    |> Keyword.put(:raw, true)
    |> Keyword.put(:retry, false)
    |> Keyword.put(:receive_timeout, @receive_timeout_ms)
    |> Keyword.put(:connect_options, timeout: @connect_timeout_ms)
    |> Keyword.put(:request_timeout, @request_timeout_ms)
  end

  @spec request(keyword(), pos_integer(), [decode_option()]) ::
          {:ok, Req.Response.t()} | {:error, atom()}
  def request(opts, max_bytes, options \\ [])
      when is_list(opts) and is_integer(max_bytes) and max_bytes > 0 and is_list(options) do
    decode_json? = Keyword.get(options, :decode_json, false)

    request_opts =
      opts
      |> request_options()
      |> Keyword.put(:into, stream_fun(max_bytes))

    case Req.request(request_opts) do
      {:ok, %Req.Response{} = response} ->
        with {:ok, response} <- finalize(response, max_bytes) do
          maybe_decode_json(response, decode_json?)
        end

      {:error, _reason} ->
        {:error, @request_failed}
    end
  rescue
    _error -> {:error, @request_failed}
  catch
    _kind, _reason -> {:error, @request_failed}
  end

  defp stream_fun(max_bytes) do
    fn
      {:data, chunk}, {request, response} when is_binary(chunk) ->
        case accumulate(response, chunk, max_bytes) do
          {:ok, response} -> {:cont, {request, response}}
          {:error, response} -> {:halt, {request, response}}
        end

      {:data, _invalid_chunk}, {request, response} ->
        {:halt, {request, reject(response)}}
    end
  end

  defp accumulate(response, chunk, max_bytes) do
    state = Req.Response.get_private(response, @state_key, %{size: 0, chunks: []})
    next_size = state.size + byte_size(chunk)

    with :ok <- validate_content_length(response, max_bytes),
         true <- next_size <= max_bytes do
      state = %{size: next_size, chunks: [chunk | state.chunks]}
      {:ok, Req.Response.put_private(response, @state_key, state)}
    else
      _rejected -> {:error, reject(response)}
    end
  end

  defp finalize(response, max_bytes) do
    case validate_content_length(response, max_bytes) do
      :ok -> finalize_stream(response)
      {:error, _reason} -> {:error, @rejected}
    end
  end

  defp finalize_stream(response) do
    case Req.Response.get_private(response, @state_key) do
      @rejected ->
        {:error, @rejected}

      nil ->
        {:ok, clear_state(response)}

      %{chunks: chunks} ->
        body = chunks |> Enum.reverse() |> IO.iodata_to_binary()
        {:ok, response |> clear_state() |> Map.put(:body, body)}

      _invalid_state ->
        {:error, @rejected}
    end
  end

  defp validate_content_length(response, max_bytes) do
    case Req.Response.get_header(response, "content-length") do
      [] ->
        :ok

      [value] when is_binary(value) ->
        validate_content_length_value(String.trim(value), max_bytes)

      _duplicate_or_invalid ->
        {:error, @rejected}
    end
  end

  defp validate_content_length_value("", _max_bytes), do: {:error, @rejected}

  defp validate_content_length_value(value, max_bytes) do
    cond do
      not Regex.match?(~r/\A[0-9]+\z/, value) ->
        {:error, @rejected}

      byte_size(value) > 20 ->
        {:error, @rejected}

      String.to_integer(value) > max_bytes ->
        {:error, @rejected}

      true ->
        :ok
    end
  end

  defp reject(response) do
    response
    |> clear_state()
    |> Map.put(:body, "")
    |> Req.Response.put_private(@state_key, @rejected)
  end

  defp clear_state(response) do
    update_in(response.private, &Map.delete(&1, @state_key))
  end

  defp maybe_decode_json(response, false), do: {:ok, response}
  defp maybe_decode_json(%Req.Response{body: ""} = response, true), do: {:ok, response}

  defp maybe_decode_json(%Req.Response{} = response, true) do
    if json_content_type?(response) do
      case Jason.decode(response.body) do
        {:ok, decoded} -> {:ok, %{response | body: decoded}}
        {:error, _reason} -> {:error, @invalid_json}
      end
    else
      {:ok, response}
    end
  end

  defp json_content_type?(response) do
    Enum.any?(Req.Response.get_header(response, "content-type"), fn value ->
      media_type = value |> String.split(";", parts: 2) |> hd() |> String.trim() |> String.downcase()
      media_type == "application/json" or String.ends_with?(media_type, "+json")
    end)
  end
end
