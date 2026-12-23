defmodule Iexcat.Brain do
  @moduledoc """
  Streaming LLM client for any endpoint in one of three wire formats:
  OpenAI Chat Completions, Anthropic Messages or OpenAI Responses.

  `stream/3` runs in the caller's process and calls `on_event` with
  `{:text, delta}`, `{:calling, true}` when the first tool call begins, then
  `{:tool_call, call}` per tool call and `{:usage, map}` once the stream
  ends. Reasoning deltas are dropped. To cancel, kill the
  process running it.

  Each adapter implements this behaviour: it builds the request and folds its
  own SSE events into the shared accumulator via `text/3`, `call/5`,
  `call_done/5` and `usage/3`.
  """

  alias Iexcat.Brain.{Anthropic, OpenAIChat, OpenAIResponses, Request, SSE}
  alias Iexcat.{Keys, ProviderError, Settings}

  @type config :: %{
          required(:format) => String.t(),
          required(:base_url) => String.t(),
          required(:model) => String.t(),
          optional(:id) => String.t(),
          optional(:api_key) => String.t() | nil,
          optional(:api_keys) => [String.t()]
        }
  @type event ::
          {:text, String.t()} | {:calling, true} | {:tool_call, map()} | {:usage, map()}
  @type result :: %{
          text: String.t(),
          tool_calls: [Request.tool_call()],
          usage: %{input_tokens: integer() | nil, output_tokens: integer() | nil}
        }

  @callback headers(config()) :: [{String.t(), String.t()}]
  @callback request(config(), Request.t()) :: {path :: String.t(), body :: map()}
  @callback handle(data :: map(), acc :: map(), on_event :: (event() -> any())) ::
              {:ok, map()} | {:error, term()}

  # Long enough for a reasoning model to think before its first byte.
  @stream_timeout 120_000
  @list_timeout 30_000

  @noop_tool %{
    name: "noop",
    description: "Does nothing. Do not call it.",
    parameters: %{"type" => "object", "properties" => %{}}
  }

  @doc "The config of a Brain provider, as `Settings.brain/2` gives it, with its stored keys."
  @spec config(map()) :: config()
  def config(brain) do
    %{
      id: brain["id"],
      format: brain["format"],
      base_url: brain["base_url"] || "",
      api_keys: Settings.keys(brain["id"]),
      model: brain["model"]
    }
  end

  @doc """
  Streams one reply. With `api_keys` in `config` instead of `api_key`, the
  keys are tried in turn (see `Iexcat.Keys`) until one works, but only while
  nothing has streamed: once text or a tool call reached `on_event`, an error
  is returned as it is. No keys at all means no key (some local servers need
  none).
  """
  @spec stream(config(), Request.t(), (event() -> any())) ::
          {:ok, result()} | {:error, ProviderError.t()}
  def stream(%{api_keys: keys} = config, %Request{} = request, on_event) do
    config = Map.delete(config, :api_keys)

    case keys do
      [] -> stream(Map.put(config, :api_key, nil), request, on_event)
      keys -> stream_rotating(config, keys, request, on_event)
    end
  end

  def stream(config, %Request{} = request, on_event) do
    with :ok <- check_base(config), do: do_stream(config, request, on_event)
  end

  defp stream_rotating(config, keys, request, on_event) do
    streamed = {__MODULE__, :streamed, make_ref()}

    on_event = fn {kind, _} = event ->
      if kind in [:text, :tool_call], do: Process.put(streamed, true)
      on_event.(event)
    end

    result =
      Keys.with_rotation(Map.get(config, :id, "brain"), keys, fn key ->
        case stream(Map.put(config, :api_key, key), request, on_event) do
          {:error, _} = error -> if Process.get(streamed), do: {:streamed, error}, else: error
          ok -> ok
        end
      end)

    Process.delete(streamed)

    case result do
      {:streamed, error} -> error
      result -> result
    end
  end

  defp do_stream(config, request, on_event) do
    adapter = adapter(config.format)
    {path, body} = adapter.request(config, Request.join_texts(request))

    into = fn {:data, data}, {req, resp} ->
      if resp.status == 200 do
        state = Req.Response.get_private(resp, :brain, %{buf: "", acc: new_acc()})
        {events, rest} = SSE.parse(state.buf <> data)

        case fold(adapter, events, state.acc, on_event) do
          {:ok, acc} ->
            if state.acc.calls == %{} and acc.calls != %{}, do: on_event.({:calling, true})
            {:cont, {req, Req.Response.put_private(resp, :brain, %{buf: rest, acc: acc})}}

          {:error, body} ->
            {:halt, {req, Req.Response.put_private(resp, :brain_error, body)}}
        end
      else
        {:cont, {req, %{resp | body: resp.body <> data}}}
      end
    end

    case Req.post(base_url(config) <> path,
           headers: adapter.headers(config),
           json: body,
           into: into,
           retry: false,
           receive_timeout: @stream_timeout
         ) do
      {:ok, %{status: 200} = resp} ->
        finish_stream(adapter, resp, request, on_event)

      {:ok, resp} ->
        {:error, error(resp.status, decode_body(resp.body), request)}

      {:error, exception} ->
        {:error, ProviderError.network(:brain, exception)}
    end
  end

  @spec list_models(config()) ::
          {:ok, [String.t()]}
          | {:ok, [String.t()], [suggested_base: String.t()]}
          | {:error, ProviderError.t()}
  def list_models(config) do
    with :ok <- check_base(config), do: do_list_models(config)
  end

  defp do_list_models(config) do
    base = base_url(config)

    case fetch_models(base <> "/models", config) do
      {:error, %ProviderError{status: 404}} = error ->
        case fetch_models(base <> "/v1/models", config) do
          {:ok, ids} -> {:ok, ids, suggested_base: base <> "/v1"}
          {:error, _} -> error
        end

      other ->
        other
    end
  end

  @doc "Sends a short request with `effort` and a tool, then without the tool if that is refused."
  @spec test_connection(config(), String.t() | nil) ::
          {:ok, %{first_token_ms: integer(), tools: boolean()}} | {:error, ProviderError.t()}
  def test_connection(config, effort \\ nil) do
    request = %Request{
      messages: [%{role: :user, content: "Say OK."}],
      tools: [@noop_tool],
      effort: effort
    }

    case timed_stream(config, request) do
      {:ok, ms} ->
        {:ok, %{first_token_ms: ms, tools: true}}

      {:error, %ProviderError{status: 400}} ->
        with {:ok, ms} <- timed_stream(config, %{request | tools: []}) do
          {:ok, %{first_token_ms: ms, tools: false}}
        end

      error ->
        error
    end
  end

  @doc """
  Classifies a failed Brain response. On a 400 the body is checked for a
  context-length complaint, then (when tools were sent) for a tools complaint.
  """
  @spec error(non_neg_integer(), term(), Request.t()) :: ProviderError.t()
  def error(status, body, %Request{} = request) do
    e = ProviderError.from_response(:brain, status, body)
    text = body |> body_text() |> String.downcase()

    cond do
      status == 400 and text =~ "context" and
          String.contains?(text, ["length", "too long", "maximum"]) ->
        %{e | kind: :context_length}

      # tool_use_failed means the model wrote a bad call, not that tools are unsupported.
      status == 400 and request.tools != [] and text =~ "tool" and
          not (text =~ "tool_use_failed") ->
        %{e | kind: :tools_unsupported}

      true ->
        e
    end
  end

  ## Accumulator helpers for adapters

  @doc false
  def new_acc, do: %{text: [], calls: %{}, usage: %{input_tokens: nil, output_tokens: nil}}

  @doc false
  def text(acc, delta, _on_event) when delta in [nil, ""], do: acc

  def text(acc, delta, on_event) do
    on_event.({:text, delta})
    %{acc | text: [acc.text | delta]}
  end

  @doc false
  def call(acc, index, id, name, args_delta) do
    call = Map.get(acc.calls, index, %{id: nil, name: nil, args: ""})
    call = %{id: call.id || id, name: call.name || name, args: call.args <> (args_delta || "")}
    %{acc | calls: Map.put(acc.calls, index, call)}
  end

  @doc false
  def call_done(acc, index, id, name, args) do
    %{acc | calls: Map.put(acc.calls, index, %{id: id, name: name, args: args || ""})}
  end

  @doc false
  def usage(acc, input, output) do
    usage = %{
      input_tokens: input || acc.usage.input_tokens,
      output_tokens: output || acc.usage.output_tokens
    }

    %{acc | usage: usage}
  end

  ## Shared request helpers for adapters

  @doc false
  def bearer(key) when key in [nil, ""], do: []
  def bearer(key), do: [{"authorization", "Bearer " <> key}]

  @doc false
  def put_if(map, _key, value) when value in [nil, "", []], do: map
  def put_if(map, key, value), do: Map.put(map, key, value)

  ## Internals

  defp adapter("openai_chat"), do: OpenAIChat
  defp adapter("anthropic"), do: Anthropic
  defp adapter("openai_responses"), do: OpenAIResponses

  defp base_url(config), do: config.base_url |> String.trim() |> String.trim_trailing("/")

  # Req raises on a URL without an http(s) scheme and host (e.g. the unset default "").
  defp check_base(config) do
    case URI.parse(base_url(config)) do
      %URI{scheme: scheme, host: host}
      when scheme in ["http", "https"] and host not in [nil, ""] ->
        :ok

      _ ->
        {:error, %ProviderError{provider: :brain, kind: :not_found, detail: "Invalid base URL."}}
    end
  end

  # Streamed (into:) responses are not JSON-decoded by Req.
  defp decode_body(body) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, decoded} -> decoded
      _ -> body
    end
  end

  defp decode_body(body), do: body

  defp fold(adapter, events, acc, on_event) do
    Enum.reduce_while(events, {:ok, acc}, fn %{data: data}, {:ok, acc} ->
      case Jason.decode(data) do
        {:ok, %{} = data} ->
          case adapter.handle(data, acc, on_event) do
            {:ok, acc} -> {:cont, {:ok, acc}}
            {:error, body} -> {:halt, {:error, body}}
          end

        _ ->
          {:cont, {:ok, acc}}
      end
    end)
  end

  defp finish_stream(adapter, resp, request, on_event) do
    with nil <- Req.Response.get_private(resp, :brain_error),
         state = Req.Response.get_private(resp, :brain, %{buf: "", acc: new_acc()}),
         # A final event may arrive without its trailing blank line.
         {events, _} = SSE.parse(state.buf <> "\n\n"),
         {:ok, acc} <- fold(adapter, events, state.acc, on_event) do
      {:ok, finish(acc, on_event)}
    else
      {:error, body} -> {:error, stream_error(body, request)}
      body -> {:error, stream_error(body, request)}
    end
  end

  # An error event inside a 200 stream is treated like a 400 so its detail is shown.
  defp stream_error(body, request), do: %{error(400, body, request) | status: nil}

  defp finish(acc, on_event) do
    calls =
      for {index, %{name: name} = call} <- Enum.sort(acc.calls), is_binary(name) do
        %{id: call.id || "call_#{index}", name: name, arguments: decode_args(call.args)}
      end

    Enum.each(calls, &on_event.({:tool_call, &1}))
    if acc.usage.input_tokens || acc.usage.output_tokens, do: on_event.({:usage, acc.usage})

    %{text: IO.iodata_to_binary(acc.text), tool_calls: calls, usage: acc.usage}
  end

  defp decode_args(json) do
    case Jason.decode(json) do
      {:ok, %{} = args} -> args
      _ -> %{}
    end
  end

  defp body_text(body) when is_binary(body), do: body

  defp body_text(body) do
    case Jason.encode(body) do
      {:ok, json} -> json
      _ -> inspect(body)
    end
  end

  defp fetch_models(url, config) do
    headers = adapter(config.format).headers(config)

    case Req.get(url, headers: headers, retry: false, receive_timeout: @list_timeout) do
      {:ok, %{status: 200, body: body}} ->
        case model_ids(body) do
          nil -> {:error, ProviderError.from_response(:brain, 200, body)}
          ids -> {:ok, ids}
        end

      {:ok, resp} ->
        {:error, ProviderError.from_response(:brain, resp.status, resp.body)}

      {:error, exception} ->
        {:error, ProviderError.network(:brain, exception)}
    end
  end

  defp model_ids(%{"data" => list}) when is_list(list), do: model_ids(list)
  defp model_ids(list) when is_list(list), do: Enum.sort(for %{"id" => id} <- list, do: id)
  defp model_ids(_), do: nil

  defp timed_stream(config, request) do
    key = {__MODULE__, :first_token}
    Process.delete(key)
    started = System.monotonic_time(:millisecond)

    on_event = fn
      {kind, _} when kind in [:text, :tool_call] ->
        Process.get(key) || Process.put(key, System.monotonic_time(:millisecond))

      _ ->
        :ok
    end

    result = stream(config, request, on_event)
    first = Process.delete(key)

    with {:ok, _} <- result do
      {:ok, (first || System.monotonic_time(:millisecond)) - started}
    end
  end
end
