defmodule Test.FakeMcp do
  @moduledoc """
  A fake MCP server on `Test.FakeHttp`. Start it from the test process,
  which gets FakeHttp's `{:http_request, name, req}` and
  `{:http_closed, name, conn}` messages.

  It serves stateless 2026-07-28 requests and answers one without that
  protocol's headers or `_meta` with a 400 error. Options:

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

  alias Test.FakeHttp

  @modern "2026-07-28"

  @doc "Starts the server and returns its URL, `<base>/mcp`."
  @spec start(term(), keyword()) :: String.t()
  def start(name, opts) do
    server = %{
      tokens: Keyword.get(opts, :tokens),
      hold: Keyword.get(opts, :hold, false),
      hold_list: Keyword.get(opts, :hold_list, false),
      result: Keyword.get(opts, :result, &default_result/1),
      sse: Keyword.get(opts, :sse, true),
      tools: Keyword.get(opts, :tools, ["tavily_search"])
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
         {:ok, message} <- decode(req.body),
         do: stateless(req, message, server)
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

  defp stateless(req, message, server) do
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
  defp reply(server, id, outcome) do
    json = Jason.encode!(Map.merge(%{"jsonrpc" => "2.0", "id" => id}, outcome))

    if server.sse,
      do: {200, [{"content-type", "text/event-stream"}], "event: message\ndata: #{json}\n\n"},
      else: {200, [{"content-type", "application/json"}], json}
  end

  defp http_error(status, id, code, message) do
    error = %{"jsonrpc" => "2.0", "id" => id, "error" => %{"code" => code, "message" => message}}
    {status, [{"content-type", "application/json"}], Jason.encode!(error)}
  end
end
