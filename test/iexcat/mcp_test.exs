defmodule Iexcat.McpTest do
  use ExUnit.Case, async: true

  import Test.FakeHttp, only: [requests: 1]

  alias Iexcat.{Mcp, ProviderError}
  alias Test.{FakeHttp, FakeMcp}

  # Each test gets a fake MCP server, started with its :mcp tag's options.
  setup context do
    %{url: FakeMcp.start(:mcp, Map.get(context, :mcp, []))}
  end

  @tag mcp: [tokens: ["good"], sse: false]
  test "tools/call and tools/list are stateless requests, answered as JSON", %{url: url} do
    assert {:ok, %{"content" => [%{"type" => "text", "text" => text}]}} =
             Mcp.call_tool(url, "good", "tavily_search", %{"query" => "cars"})

    assert %{"answer" => _, "results" => [_ | _]} = Jason.decode!(text)

    assert_receive {:http_request, :mcp, %{method: "POST", path: "/mcp"} = call}

    assert %{
             "content-type" => "application/json",
             "accept" => "application/json, text/event-stream",
             "mcp-protocol-version" => "2026-07-28",
             "mcp-method" => "tools/call",
             "mcp-name" => "tavily_search",
             "authorization" => "Bearer good"
           } = call.headers

    assert %{
             "jsonrpc" => "2.0",
             "id" => id,
             "method" => "tools/call",
             "params" => %{
               "name" => "tavily_search",
               "arguments" => %{"query" => "cars"},
               "_meta" => meta
             }
           } = Jason.decode!(call.body)

    assert is_integer(id) and id > 0
    assert meta["io.modelcontextprotocol/protocolVersion"] == "2026-07-28"
    assert meta["io.modelcontextprotocol/clientCapabilities"] == %{}

    assert meta["io.modelcontextprotocol/clientInfo"] == %{
             "name" => "iexcat",
             "version" => to_string(Application.spec(:iexcat, :vsn))
           }

    # tools/list has params too (they carry _meta), and no mcp-name.
    assert {:ok, [%{"name" => "tavily_search"}]} = Mcp.list_tools(url, "good")
    assert_receive {:http_request, :mcp, list}
    assert list.headers["mcp-method"] == "tools/list"
    refute Map.has_key?(list.headers, "mcp-name")

    assert %{"id" => list_id, "method" => "tools/list", "params" => %{"_meta" => list_meta}} =
             Jason.decode!(list.body)

    assert list_id != id
    assert list_meta["io.modelcontextprotocol/protocolVersion"] == "2026-07-28"
    refute_received {:http_request, :mcp, _}
  end

  test "reads an SSE answer that follows a notification" do
    url =
      http(fn req ->
        %{"id" => id} = Jason.decode!(req.body)

        progress =
          Jason.encode!(%{
            jsonrpc: "2.0",
            method: "notifications/progress",
            params: %{progressToken: 1, progress: 1}
          })

        other = Jason.encode!(%{jsonrpc: "2.0", id: id + 1, result: %{content: []}})

        body =
          ":\r\n\r\n" <>
            "event: message\r\ndata: #{progress}\r\n\r\n" <>
            "data: #{other}\r\n\r\n" <>
            ~s(data: {"jsonrpc":"2.0","id":#{id},) <>
            ~s("result":{"content":[{"type":"text","text":"Seattle: rain"}]}}\r\n\r\n)

        {200, [{"content-type", "text/event-stream"}], body}
      end)

    assert {:ok, %{"content" => [%{"text" => "Seattle: rain"}]}} =
             Mcp.call_tool(url, "t", "get_weather", %{"location" => "Seattle"})
  end

  test "a server that wants the older initialize handshake is an error, after one request" do
    url =
      http(fn req ->
        error = %{code: -32000, message: "Bad Request: No valid session ID provided"}
        body = Jason.encode!(%{jsonrpc: "2.0", id: Jason.decode!(req.body)["id"], error: error})
        {400, [{"content-type", "application/json"}], body}
      end)

    assert {:error,
            %ProviderError{
              provider: :tavily,
              kind: :bad_request,
              status: 400,
              detail: "Bad Request: No valid session ID provided"
            }} = Mcp.list_tools(url, "t")

    assert [_] = requests(:http)
  end

  test "a wrong address or a web page is an error the user can act on" do
    html = "<!doctype html><html><body>data: hello</body></html>"

    for {status, body, line} <- [
          {404, "", "couldn't find that model or address"},
          {405, "", "couldn't find that model or address"},
          {400, html, "couldn't find that model or address"},
          {200, html, "returned an error"},
          {502, html, "returned an error (502)"}
        ] do
      url = http({status, body}, fn _req -> {status, [{"content-type", "text/html"}], body} end)

      for result <- [Mcp.list_tools(url, "t"), Mcp.call_tool(url, "t", "tavily_search", %{})] do
        assert {:error, %ProviderError{} = e} = result
        assert ProviderError.message(e) =~ "Tavily " <> line
      end
    end
  end

  @tag mcp: [hold: true]
  test "tool errors become provider errors", %{url: url} do
    for {result, kind} <- [
          {{:tool_error, "Usage limit exceeded"}, :quota},
          {{:tool_error, "Rate limit reached, slow down"}, :rate_limited},
          {{:tool_error, "Search failed"}, :unknown},
          {{:rpc_error, -32603, "Too Many Requests"}, :rate_limited},
          {{:rpc_error, -32603, "Out of credits"}, :quota}
        ] do
      task = Task.async(fn -> Mcp.call_tool(url, "t", "tavily_search", %{"query" => "q"}) end)
      assert_receive {:http_request, :mcp, req}, 5_000
      FakeMcp.release(req, result)
      detail = elem(result, tuple_size(result) - 1)

      assert {:error,
              %ProviderError{provider: :tavily, kind: ^kind, status: nil, detail: ^detail}} =
               Task.await(task)
    end
  end

  @tag mcp: [tokens: ["good"]]
  test "a bad token is :auth", %{url: url} do
    assert {:error,
            %ProviderError{
              provider: :tavily,
              kind: :auth,
              status: 401,
              detail: "invalid or disabled token"
            } = e} = Mcp.call_tool(url, "bad", "tavily_search", %{"query" => "q"})

    assert ProviderError.message(e) == "Tavily rejected the key. Update it in Settings."
    assert [_] = requests(:mcp)
  end

  test "a 429 is :rate_limited and a 402 about credits is :quota" do
    for {status, body, kind} <- [
          {429, ~s({"error":"Too many requests"}), :rate_limited},
          {402, ~s({"error":"Out of credits"}), :quota}
        ] do
      url = http(status, fn _req -> {status, [{"content-type", "application/json"}], body} end)

      assert {:error, %ProviderError{provider: :tavily, kind: ^kind, status: ^status}} =
               Mcp.call_tool(url, "t", "tavily_search", %{"query" => "q"})
    end
  end

  # Req drops the token on a redirect to another origin, so an http to
  # https redirect looked like a rejected key.
  test "a redirect isn't followed: it is an error with its status" do
    url = http(fn req -> {308, [{"location", "http://#{req.headers["host"]}/mcp"}], ""} end)

    assert {:error, %ProviderError{provider: :tavily, kind: :not_found, status: 308}} =
             Mcp.call_tool(url, "t", "tavily_search", %{"query" => "q"})

    assert [_] = requests(:http)
  end

  test "a closed port is :network" do
    {:ok, listen} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(listen)
    :ok = :gen_tcp.close(listen)
    url = "http://127.0.0.1:#{port}/mcp"

    assert {:error, %ProviderError{provider: :tavily, kind: :network} = e} =
             Mcp.call_tool(url, "t", "tavily_search", %{"query" => "q"})

    assert ProviderError.message(e) =~ "Couldn't reach Tavily."
  end

  # The connection attempt raises or exits on such a port.
  test "a port that can't exist is :network" do
    assert {:error, %ProviderError{provider: :tavily, kind: :network}} =
             Mcp.list_tools("http://127.0.0.1:99999/mcp", "t")
  end

  # Every form that stores a token asks this first: Mint would put a header
  # value it can't send, token and all, into its error message.
  test "sendable? refuses what a header can't carry" do
    assert Mcp.sendable?("th-one_two.3")
    for token <- ["th-one\ntwo", "th one", "th-café", "", nil], do: refute(Mcp.sendable?(token))
  end

  # An inline server.
  defp http(name \\ :http, handler), do: FakeHttp.start(name, handler) <> "/mcp"
end
