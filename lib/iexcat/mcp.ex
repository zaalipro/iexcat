defmodule Iexcat.Mcp do
  @moduledoc """
  A small MCP client over Streamable HTTP, for `tools/call` and `tools/list`.

  The first request to a URL is a stateless 2026-07-28 request, and its
  answer decides which protocol the URL speaks:

    * a 2xx, a 400 with a modern error (`-32020`, `-32021` or `-32022`) or
      a 404 with `-32601`: the modern one. A modern error is returned as an
      error, without falling back;
    * any other 4xx but 401, 402, 403 and 429, or a `-32022` (unsupported
      version) whose `supported` list has older versions but not
      2026-07-28: an older one. The client sends `initialize` (asking for
      2025-11-25 and taking the version the server picks) and
      `notifications/initialized`, then uses the server's session;
    * anything else (401, 402, 403, 429, a 3xx, a 5xx, no answer at all):
      nothing. The error is returned and the next call asks again.

  Redirects aren't followed, because Req drops the token when one leads to
  another origin: a 3xx is an error with its status.

  Each URL's protocol and session stay cached in memory until `forget/1`,
  or until an answer says the server now speaks the other protocol: that
  call fails, and the next one asks again. A 404 on a cached session means
  it expired: the call starts one new session and tries again.

  Answers may be JSON or SSE. A JSON-RPC error or an `isError: true` result
  becomes a `ProviderError` whose kind comes from its text, so key rotation
  and the fallback provider still work when a failure arrives inside a 200.

  The GenServer only owns the table; calls run in the caller.
  """
  use GenServer

  alias Iexcat.ProviderError

  @table __MODULE__
  @modern "2026-07-28"
  @legacy "2025-11-25"
  @modern_errors [-32020, -32021, -32022]

  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @impl true
  def init(nil) do
    :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])
    {:ok, nil}
  end

  @doc """
  Calls the tool `name` with `args` and returns the JSON-RPC `result`.

  Options: `provider:` names the provider in errors (default `:tavily`) and
  `receive_timeout:` (default 20 s).
  """
  @spec call_tool(String.t(), String.t(), String.t(), map(), keyword()) ::
          {:ok, map()} | {:error, ProviderError.t()}
  def call_tool(url, token, name, args, opts \\ []) do
    url
    |> call(token, "tools/call", %{"name" => name, "arguments" => args}, opts)
    |> request()
  end

  @doc "The tools the server lists (the first page only). Takes `call_tool/5`'s options."
  @spec list_tools(String.t(), String.t(), keyword()) ::
          {:ok, [map()]} | {:error, ProviderError.t()}
  def list_tools(url, token, opts \\ []) do
    call = call(url, token, "tools/list", %{}, opts)

    case request(call) do
      {:ok, %{"tools" => tools}} when is_list(tools) -> {:ok, tools}
      {:ok, _result} -> {:error, unexpected(call, "tools/list gave no tool list")}
      {:error, _} = error -> error
    end
  end

  @doc "Forgets which protocol `url` speaks, and its session, so the next call asks again."
  @spec forget(String.t()) :: :ok
  def forget(url) do
    :ets.delete(@table, url)
    :ok
  end

  defp call(url, token, method, params, opts) do
    %{
      url: url,
      token: token,
      method: method,
      params: params,
      provider: Keyword.get(opts, :provider, :tavily),
      receive_timeout: Keyword.get(opts, :receive_timeout, 20_000)
    }
  end

  defp request(call) do
    if sendable?(call.token) do
      case :ets.lookup(@table, call.url) do
        [] -> probe(call)
        [{_url, :modern}] -> modern(call)
        [{_url, {:legacy, version, session}}] -> legacy(call, version, session, true)
      end
    else
      {:error,
       %ProviderError{
         provider: call.provider,
         kind: :auth,
         detail: "the token has characters a header can't carry"
       }}
    end
  end

  # Mint puts a header value it can't send, token and all, into its error
  # message: such a token never gets that far.
  @doc "Whether a header can carry `token`: visible ASCII only, so no spaces."
  @spec sendable?(term()) :: boolean()
  def sendable?(token), do: is_binary(token) and token =~ ~r/\A[\x21-\x7E]+\z/

  defp probe(call) do
    with {:ok, resp, id} <- post(call, :modern) do
      case era(resp) do
        :modern ->
          remember(call.url, :modern)
          result(call, resp, id)

        :legacy ->
          with {:ok, version, session} <- start_session(call),
               do: legacy(call, version, session, false)

        nil ->
          result(call, resp, id)
      end
    end
  end

  # What the first answer from a URL says about its protocol. A rejected
  # key, a rate limit or an empty balance says nothing about it.
  defp era(%{status: status}) when status in 200..299, do: :modern
  defp era(%{status: status}) when status in [401, 402, 403, 429], do: nil

  defp era(%{status: status} = resp) when status in 400..499,
    do: if(modern_error?(resp) and not only_older?(resp), do: :modern, else: :legacy)

  defp era(_resp), do: nil

  # An error only a server that knows the modern protocol gives.
  defp modern_error?(%{status: 400} = resp), do: error(resp)["code"] in @modern_errors
  defp modern_error?(%{status: 404} = resp), do: error(resp)["code"] == -32601
  defp modern_error?(_resp), do: false

  # Whether an unsupported-version error leaves only the versions that start
  # with `initialize`. Versions are dates, so they compare as text.
  defp only_older?(resp) do
    case error(resp) do
      %{"code" => -32022, "data" => %{"supported" => versions}} when is_list(versions) ->
        @modern not in versions and Enum.any?(versions, &(is_binary(&1) and &1 < @modern))

      _error ->
        false
    end
  end

  defp error(resp) do
    Enum.find_value(resp.messages, %{}, fn
      %{"error" => %{} = error} -> error
      _message -> nil
    end)
  end

  defp modern(call) do
    with {:ok, resp, id} <- post(call, :modern) do
      if era(resp) == :legacy, do: forget(call.url, :modern)
      result(call, resp, id)
    end
  end

  defp legacy(call, version, session, renew?) do
    with {:ok, resp, id} <- post(call, {:legacy, version, session}) do
      expired? = renew? and resp.status == 404 and session != nil
      if expired? or modern_error?(resp), do: forget(call.url, {:legacy, version, session})

      if expired? do
        with {:ok, version, session} <- start_session(call),
             do: legacy(call, version, session, false)
      else
        result(call, resp, id)
      end
    end
  end

  defp start_session(call) do
    params = %{"protocolVersion" => @legacy, "capabilities" => %{}, "clientInfo" => client_info()}
    init = %{call | method: "initialize", params: params}

    with {:ok, resp, id} <- post(init, :initialize),
         {:ok, %{"protocolVersion" => version}} when is_binary(version) <- result(init, resp, id),
         :ok <- initialized(call, version, resp.session) do
      remember(call.url, {:legacy, version, resp.session})
      {:ok, version, resp.session}
    else
      {:ok, _result} -> {:error, unexpected(call, "initialize gave no protocol version")}
      {:error, _} = error -> error
    end
  end

  defp initialized(call, version, session) do
    message = %{"jsonrpc" => "2.0", "method" => "notifications/initialized"}

    case send_message(call, {:legacy, version, session}, message) do
      {:ok, %{status: status}} when status in 200..299 ->
        :ok

      {:ok, resp} ->
        {:error, ProviderError.from_response(call.provider, resp.status, error_body(resp))}

      {:error, _} = error ->
        error
    end
  end

  defp remember(url, era), do: :ets.insert(@table, {url, era})

  # Only `era`: another call may have remembered a newer one meanwhile.
  defp forget(url, era), do: :ets.delete_object(@table, {url, era})

  # Sends `call` as a JSON-RPC request in `style`: :modern, :initialize or
  # {:legacy, version, session}.
  defp post(call, style) do
    id = System.unique_integer([:positive])

    message = %{
      "jsonrpc" => "2.0",
      "id" => id,
      "method" => call.method,
      "params" => params(call, style)
    }

    with {:ok, resp} <- send_message(call, style, message), do: {:ok, resp, id}
  end

  defp params(call, :modern), do: Map.put(call.params, "_meta", meta())
  defp params(call, _style), do: call.params

  defp meta do
    %{
      "io.modelcontextprotocol/protocolVersion" => @modern,
      "io.modelcontextprotocol/clientInfo" => client_info(),
      "io.modelcontextprotocol/clientCapabilities" => %{}
    }
  end

  defp client_info,
    do: %{"name" => "iexcat", "version" => to_string(Application.spec(:iexcat, :vsn))}

  defp send_message(call, style, message) do
    headers = [
      {"content-type", "application/json"},
      {"accept", "application/json, text/event-stream"} | style_headers(call, style)
    ]

    case http(call, headers, message) do
      {:ok, resp} -> {:ok, read(resp)}
      {:error, reason} -> {:error, ProviderError.network(call.provider, reason)}
    end
  end

  defp style_headers(call, :modern) do
    name = if call.method == "tools/call", do: [{"mcp-name", call.params["name"]}], else: []
    [{"mcp-protocol-version", @modern}, {"mcp-method", call.method} | name]
  end

  defp style_headers(_call, :initialize), do: []
  defp style_headers(_call, {:legacy, version, nil}), do: [{"mcp-protocol-version", version}]

  defp style_headers(_call, {:legacy, version, session}),
    do: [{"mcp-protocol-version", version}, {"mcp-session-id", session}]

  # A raise or an exit inside Req is a network error too.
  defp http(call, headers, message) do
    Req.request(
      method: :post,
      url: call.url,
      headers: headers,
      auth: {:bearer, call.token},
      json: message,
      decode_body: false,
      retry: false,
      redirect: false,
      receive_timeout: call.receive_timeout
    )
  rescue
    e -> {:error, e}
  catch
    :exit, reason -> {:error, reason}
  end

  # The status, the session header and the body as JSON-RPC messages.
  defp read(%Req.Response{status: status, body: body} = resp) do
    messages = if event_stream?(resp), do: events(body), else: decode(body)
    session = List.first(Req.Response.get_header(resp, "mcp-session-id"))
    %{status: status, session: session, messages: messages, body: body}
  end

  defp event_stream?(resp) do
    resp
    |> Req.Response.get_header("content-type")
    |> Enum.any?(&String.starts_with?(String.downcase(&1), "text/event-stream"))
  end

  # Server-sent events: a blank line ends an event and its data lines are
  # joined. Comments, other fields and events without data are skipped.
  defp events(body) do
    body
    |> String.replace(["\r\n", "\r"], "\n")
    |> String.split("\n\n")
    |> Enum.flat_map(fn event ->
      case event_data(event) do
        "" -> []
        data -> decode(data)
      end
    end)
  end

  defp event_data(event) do
    event
    |> String.split("\n")
    |> Enum.flat_map(fn
      "data:" <> value -> [String.replace_prefix(value, " ", "")]
      "data" -> [""]
      _comment_or_other_field -> []
    end)
    |> Enum.join("\n")
  end

  defp decode(json) do
    case Jason.decode(json) do
      {:ok, message} -> [message]
      {:error, _} -> []
    end
  end

  # The result answering request `id`. Notifications and other messages
  # are skipped.
  defp result(call, %{status: status} = resp, id) when status in 200..299 do
    case Enum.find(resp.messages, &match?(%{"id" => ^id}, &1)) do
      %{"error" => error} ->
        {:error, failure(call, error_text(error))}

      %{"result" => %{"isError" => true} = result} ->
        {:error, failure(call, content_text(result))}

      %{"result" => result} when is_map(result) ->
        {:ok, result}

      _ ->
        {:error, unexpected(call, "no response")}
    end
  end

  defp result(call, resp, _id),
    do: {:error, ProviderError.from_response(call.provider, resp.status, error_body(resp))}

  # A failure reported inside a 200 gets its kind from its text.
  defp failure(call, text) do
    lower = String.downcase(text)

    kind =
      cond do
        String.contains?(lower, ["rate limit", "too many requests"]) -> :rate_limited
        String.contains?(lower, ["quota", "credit", "limit"]) -> :quota
        true -> :unknown
      end

    %ProviderError{provider: call.provider, kind: kind, detail: text}
  end

  defp error_text(%{"message" => message}) when is_binary(message), do: message
  defp error_text(_error), do: "JSON-RPC error"

  defp content_text(result) do
    texts =
      for %{"type" => "text", "text" => text} <- List.wrap(result["content"]),
          is_binary(text),
          do: text

    if texts == [], do: "tool error", else: Enum.join(texts, "\n")
  end

  # A decoded JSON body for ProviderError's detail, else the raw body.
  defp error_body(%{messages: [message]}), do: message
  defp error_body(resp), do: resp.body

  defp unexpected(call, detail),
    do: %ProviderError{provider: call.provider, kind: :unknown, detail: detail}
end
