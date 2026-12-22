defmodule Test.FakeMcp do
  @moduledoc """
  A fake MCP server on `Test.FakeHttp`. Start it from the test process,
  which gets FakeHttp's `{:http_request, name, req}` and
  `{:http_closed, name, conn}` messages.

  Options:

    * `mode:` `:modern` (default) serves stateless 2026-07-28 requests and
      answers a request without the modern headers or `_meta` with a modern
      400 error. `:legacy` wants `initialize` and a session first, and picks
      2025-06-18, as the hikari proxy does. It answers the stateless request
      with 400 and a body that isn't a modern error, gives `initialize` an
      `mcp-session-id` header, answers `notifications/initialized` with 202
      and an unknown session with 404.
    * `session: false` makes a `:legacy` server sessionless: `initialize`
      gets no `mcp-session-id` header and no request needs one. It still
      refuses the stateless request, for its protocol version.
    * `tokens:` the Bearer tokens it accepts. Any other token gets 401
      `{"error":"invalid or disabled token"}`. Without it, any token works.
    * `hold:` holds each `tools/call` until `release/2`.
    * `hold_list:` holds each `tools/list` until `release/2`.
    * `result:` `fn args -> {:ok, payload} | {:tool_error, text} |
      {:rpc_error, code, message} end` answers `tools/call`. The default
      answers with a `tavily_payload/2` about the query.
    * `sse:` answers as SSE (default true) or as JSON.
    * `tools:` the tool names `tools/list` offers (default `["tavily_search"]`).
  """

  import ExUnit.Callbacks, only: [start_supervised!: 2]

  alias Test.FakeHttp

  @modern "2026-07-28"
  @legacy "2025-06-18"

  @doc "Starts the server and returns its URL, `<base>/mcp`."
  @spec start(term(), keyword()) :: String.t()
  def start(name, opts) do
    sessions = start_supervised!({Agent, fn -> MapSet.new() end}, id: {__MODULE__, name})
    Process.put({__MODULE__, name}, sessions)

    server = %{
      mode: Keyword.get(opts, :mode, :modern),
      session?: Keyword.get(opts, :session, true),
      tokens: Keyword.get(opts, :tokens),
      hold: Keyword.get(opts, :hold, false),
      hold_list: Keyword.get(opts, :hold_list, false),
      result: Keyword.get(opts, :result, &default_result/1),
      sse: Keyword.get(opts, :sse, true),
      tools: Keyword.get(opts, :tools, ["tavily_search"]),
      sessions: sessions
    }

    FakeHttp.start(name, &handle(&1, server)) <> "/mcp"
  end

  @doc """
  Answers a held request: a `tools/call` with `result`, shaped like a
  `result:` function's return, and a `tools/list` with the `tools:` list,
  whatever `result` is.
  """
  @spec release(map(), term()) :: :ok
  def release(req, result), do: FakeHttp.release(req.conn, result)

  @doc "Forgets every session issued so far, so the next request carrying one gets 404."
  @spec expire_sessions(term()) :: :ok
  def expire_sessions(name) do
    sessions =
      Process.get({__MODULE__, name}) ||
        raise "this process started no FakeMcp named #{inspect(name)}"

    Agent.update(sessions, fn _ -> MapSet.new() end)
  end

  @doc "The JSON `tavily_search` returns. Each result is a map with `:title`, `:url` and `:content`."
  @spec tavily_payload(String.t() | nil, [map()]) :: map()
  def tavily_payload(answer, results) do
    results =
      for r <- results do
        %{"title" => r.title, "url" => r.url, "content" => r.content, "score" => 0.9}
      end

    %{"answer" => answer, "results" => results}
  end

  defp default_result(args) do
    query = args["query"]
    results = [%{title: "About #{query}", url: "https://example.com/", content: "On #{query}."}]
    {:ok, tavily_payload("An answer about #{query}.", results)}
  end

  defp handle(%{method: "POST", path: "/mcp"} = req, server) do
    with :ok <- authorize(req, server.tokens),
         {:ok, message} <- decode(req.body) do
      case server.mode do
        :modern -> modern(req, message, server)
        :legacy -> legacy(req, message, server)
      end
    end
  end

  defp handle(%{path: "/mcp"}, _server), do: {405, [], ""}
  defp handle(_req, _server), do: {404, [], ""}

  defp authorize(req, tokens) do
    with "Bearer " <> token <- req.headers["authorization"],
         true <- tokens == nil or token in tokens do
      :ok
    else
      _ ->
        {401, [{"content-type", "application/json"}], ~s({"error":"invalid or disabled token"})}
    end
  end

  defp decode(body) do
    case Jason.decode(body) do
      {:ok, %{} = message} -> {:ok, message}
      _ -> http_error(400, nil, -32700, "Parse error")
    end
  end

  defp modern(req, message, server) do
    params = message["params"] || %{}
    version = get_in(params, ["_meta", "io.modelcontextprotocol/protocolVersion"])

    cond do
      req.headers["mcp-protocol-version"] != @modern or
        req.headers["mcp-method"] != message["method"] or
          (message["method"] == "tools/call" and req.headers["mcp-name"] != params["name"]) ->
        http_error(400, message["id"], -32020, "Header mismatch")

      version != @modern ->
        http_error(400, message["id"], -32602, "Missing or wrong _meta protocol version")

      true ->
        dispatch(message, server)
    end
  end

  # The errors and statuses of the MCP TypeScript SDK's stateful server.
  defp legacy(req, message, server) do
    session = req.headers["mcp-session-id"]

    cond do
      message["method"] == "initialize" ->
        initialize(message, server)

      server.session? and session == nil ->
        http_error(400, nil, -32000, "Bad Request: No valid session ID provided")

      server.session? and not Agent.get(server.sessions, &MapSet.member?(&1, session)) ->
        http_error(404, nil, -32001, "Session not found")

      req.headers["mcp-protocol-version"] not in [nil, @legacy] ->
        http_error(400, nil, -32000, "Bad Request: Unsupported protocol version")

      message["method"] == "notifications/initialized" ->
        {202, [], ""}

      true ->
        dispatch(message, server)
    end
  end

  defp initialize(message, server) do
    headers =
      if server.session? do
        session = "session-#{System.unique_integer([:positive])}"
        Agent.update(server.sessions, &MapSet.put(&1, session))
        [{"mcp-session-id", session}]
      else
        []
      end

    result = %{
      "protocolVersion" => @legacy,
      "capabilities" => %{"tools" => %{}},
      "serverInfo" => %{"name" => "fake-mcp", "version" => "1.0.0"}
    }

    reply(server, message["id"], %{"result" => result}, headers)
  end

  defp dispatch(message, server) do
    id = message["id"]
    params = message["params"] || %{}

    case message["method"] do
      "tools/list" ->
        tools = for name <- server.tools, do: %{"name" => name, "inputSchema" => %{}}
        listed = fn _result -> reply(server, id, %{"result" => %{"tools" => tools}}) end
        if server.hold_list, do: {:hold, listed}, else: listed.(nil)

      "tools/call" ->
        cond do
          params["name"] not in server.tools ->
            answer(server, id, {:rpc_error, -32602, "Unknown tool: #{params["name"]}"})

          server.hold ->
            {:hold, &answer(server, id, &1)}

          true ->
            answer(server, id, server.result.(params["arguments"]))
        end

      _ ->
        http_error(404, id, -32601, "Method not found")
    end
  end

  defp answer(server, id, {:ok, payload}) do
    result = %{
      "content" => [%{"type" => "text", "text" => Jason.encode!(payload)}],
      "structuredContent" => payload,
      "isError" => false
    }

    reply(server, id, %{"result" => result})
  end

  defp answer(server, id, {:tool_error, text}) do
    result = %{"content" => [%{"type" => "text", "text" => text}], "isError" => true}
    reply(server, id, %{"result" => result})
  end

  defp answer(server, id, {:rpc_error, code, message}),
    do: reply(server, id, %{"error" => %{"code" => code, "message" => message}})

  # A 200 carrying one JSON-RPC response, as SSE or as JSON.
  defp reply(server, id, outcome, headers \\ []) do
    json = Jason.encode!(Map.merge(%{"jsonrpc" => "2.0", "id" => id}, outcome))

    if server.sse,
      do:
        {200, [{"content-type", "text/event-stream"} | headers],
         "event: message\ndata: #{json}\n\n"},
      else: {200, [{"content-type", "application/json"} | headers], json}
  end

  defp http_error(status, id, code, message) do
    error = %{"jsonrpc" => "2.0", "id" => id, "error" => %{"code" => code, "message" => message}}
    {status, [{"content-type", "application/json"}], Jason.encode!(error)}
  end
end
