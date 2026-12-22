defmodule Iexcat.McpTest do
  # Not async: which protocol each URL speaks is cached for the whole node.
  use ExUnit.Case

  import Test.FakeHttp, only: [requests: 1]

  alias Iexcat.{Mcp, ProviderError}
  alias Test.{FakeHttp, FakeMcp}

  # Each test gets a fake MCP server, started with its :mcp tag's options.
  # Ports are reused between tests, so forget what this URL spoke before.
  setup context do
    url = FakeMcp.start(:mcp, Map.get(context, :mcp, []))
    Mcp.forget(url)
    %{url: url}
  end

  @tag mcp: [tokens: ["good"], sse: false]
  test "a modern server answers a stateless tools/call", %{url: url} do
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

        # One message may span several data lines.
        body =
          ":\r\n\r\n" <>
            "event: message\r\ndata: #{progress}\r\n\r\n" <>
            "data: #{other}\r\n\r\n" <>
            ~s(data: {"jsonrpc":"2.0","id":#{id},\r\n) <>
            ~s(data: "result":{"content":[{"type":"text","text":"Seattle: rain"}]}}\r\n\r\n)

        {200, [{"content-type", "text/event-stream"}], body}
      end)

    assert {:ok, %{"content" => [%{"text" => "Seattle: rain"}]}} =
             Mcp.call_tool(url, "t", "get_weather", %{"location" => "Seattle"})
  end

  @tag mcp: [mode: :legacy, tokens: ["good"]]
  test "falls back to initialize on a legacy server and remembers it", %{url: url} do
    assert {:ok, %{"content" => [_]}} =
             Mcp.call_tool(url, "good", "tavily_search", %{"query" => "cars"})

    assert_receive {:http_request, :mcp, probe}
    assert probe.headers["mcp-protocol-version"] == "2026-07-28"
    assert %{"method" => "tools/call"} = Jason.decode!(probe.body)

    assert_receive {:http_request, :mcp, init}
    refute Map.has_key?(init.headers, "mcp-protocol-version")
    refute Map.has_key?(init.headers, "mcp-session-id")
    assert init.headers["authorization"] == "Bearer good"

    assert %{
             "method" => "initialize",
             "params" => %{
               "protocolVersion" => "2025-11-25",
               "capabilities" => %{},
               "clientInfo" => %{"name" => "iexcat"}
             }
           } = Jason.decode!(init.body)

    # The fake speaks 2025-06-18, as the hikari proxy does: that version is used.
    assert_receive {:http_request, :mcp, initialized}

    assert %{"mcp-session-id" => session, "mcp-protocol-version" => "2025-06-18"} =
             initialized.headers

    assert Jason.decode!(initialized.body) == %{
             "jsonrpc" => "2.0",
             "method" => "notifications/initialized"
           }

    assert_receive {:http_request, :mcp, call}

    assert %{"mcp-session-id" => ^session, "mcp-protocol-version" => "2025-06-18"} =
             call.headers

    refute Map.has_key?(call.headers, "mcp-method")
    assert %{"method" => "tools/call", "params" => params} = Jason.decode!(call.body)
    refute Map.has_key?(params, "_meta")

    assert {:ok, _} = Mcp.call_tool(url, "good", "tavily_search", %{"query" => "boats"})
    assert_receive {:http_request, :mcp, again}
    assert again.headers["mcp-session-id"] == session
    assert %{"method" => "tools/call"} = Jason.decode!(again.body)
    refute_received {:http_request, :mcp, _}
  end

  @tag mcp: [mode: :legacy]
  test "initializes again once after a legacy 404", %{url: url} do
    assert {:ok, _} = Mcp.call_tool(url, "t", "tavily_search", %{"query" => "a"})
    assert length(requests(:mcp)) == 4
    :ok = FakeMcp.expire_sessions(:mcp)

    assert {:ok, %{"content" => [_]}} =
             Mcp.call_tool(url, "t", "tavily_search", %{"query" => "b"})

    assert [expired, init, initialized, retry] = requests(:mcp)

    assert Enum.map([expired, init, initialized, retry], &method/1) ==
             ["tools/call", "initialize", "notifications/initialized", "tools/call"]

    assert retry.headers["mcp-session-id"] == initialized.headers["mcp-session-id"]
    refute retry.headers["mcp-session-id"] == expired.headers["mcp-session-id"]
  end

  # A server may give no session at all: then no later request carries one.
  @tag mcp: [mode: :legacy, session: false, tokens: ["good"]]
  test "a legacy server without sessions is called without a session header", %{url: url} do
    assert {:ok, %{"content" => [%{"text" => text}]}} =
             Mcp.call_tool(url, "good", "tavily_search", %{"query" => "cars"})

    assert %{"answer" => "An answer about cars."} = Jason.decode!(text)

    # The second call starts from the remembered protocol.
    assert {:ok, _} = Mcp.call_tool(url, "good", "tavily_search", %{"query" => "boats"})

    assert [_probe, init, initialized, call, again] = reqs = requests(:mcp)

    assert Enum.map(reqs, &method/1) ==
             ["tools/call", "initialize", "notifications/initialized"] ++
               ["tools/call", "tools/call"]

    refute Map.has_key?(init.headers, "mcp-session-id")

    for req <- [initialized, call, again] do
      refute Map.has_key?(req.headers, "mcp-session-id")
      assert req.headers["mcp-protocol-version"] == "2025-06-18"
    end
  end

  test "a session that keeps expiring is renewed only once per call" do
    url =
      http(fn req ->
        message = Jason.decode!(req.body)

        cond do
          message["method"] == "initialize" ->
            session = "s#{System.unique_integer([:positive])}"
            result = %{protocolVersion: "2025-06-18", capabilities: %{}}
            body = Jason.encode!(%{jsonrpc: "2.0", id: message["id"], result: result})
            {200, [{"content-type", "application/json"}, {"mcp-session-id", session}], body}

          message["method"] == "notifications/initialized" ->
            {202, [], ""}

          Map.has_key?(req.headers, "mcp-session-id") ->
            {404, [], ""}

          true ->
            {400, [], ""}
        end
      end)

    assert {:error, %ProviderError{kind: :not_found, status: 404}} =
             Mcp.call_tool(url, "t", "tavily_search", %{})

    assert {:error, %ProviderError{kind: :not_found, status: 404}} =
             Mcp.call_tool(url, "t", "tavily_search", %{})

    # The first call's 404 came on a brand-new session; the second call
    # renews its expired session once, then gives up.
    assert Enum.map(requests(:http), &method/1) ==
             ["tools/call", "initialize", "notifications/initialized", "tools/call"] ++
               ["tools/call", "initialize", "notifications/initialized", "tools/call"]
  end

  test "a modern error doesn't fall back" do
    url =
      http(fn req ->
        %{"id" => id} = Jason.decode!(req.body)

        error = %{
          code: -32022,
          message: "Unsupported protocol version",
          data: %{supported: ["2027-03-01"], requested: "2026-07-28"}
        }

        body = Jason.encode!(%{jsonrpc: "2.0", id: id, error: error})
        {400, [{"content-type", "application/json"}], body}
      end)

    assert {:error,
            %ProviderError{
              provider: :tavily,
              status: 400,
              detail: "Unsupported protocol version"
            }} = Mcp.call_tool(url, "t", "tavily_search", %{"query" => "q"})

    assert Enum.map(requests(:http), &method/1) == ["tools/call"]
  end

  # A stateful server built on the MCP Go SDK speaks only the older versions
  # and says so with the modern error, for the client to pick one.
  test "an unsupported-version error that lists only older versions falls back" do
    url =
      http(fn req ->
        message = Jason.decode!(req.body)
        json = [{"content-type", "application/json"}]

        cond do
          req.headers["mcp-protocol-version"] == "2026-07-28" ->
            unsupported(message["id"], ["2025-11-25", "2025-06-18"])

          message["method"] == "initialize" ->
            result = %{protocolVersion: "2025-11-25", capabilities: %{}}
            {200, json, Jason.encode!(%{jsonrpc: "2.0", id: message["id"], result: result})}

          message["method"] == "notifications/initialized" ->
            {202, [], ""}

          true ->
            result = %{tools: [%{name: "tavily_search"}]}
            {200, json, Jason.encode!(%{jsonrpc: "2.0", id: message["id"], result: result})}
        end
      end)

    assert {:ok, [%{"name" => "tavily_search"}]} = Mcp.list_tools(url, "t")
    assert {:ok, [%{"name" => "tavily_search"}]} = Mcp.list_tools(url, "t")

    assert Enum.map(requests(:http), &method/1) ==
             ["tools/list", "initialize", "notifications/initialized", "tools/list", "tools/list"]
  end

  test "an unsupported-version error without a usable list doesn't fall back" do
    for supported <- [[], nil, ["2026-07-28", "2025-11-25"]] do
      url = http({:unsupported, supported}, &unsupported(Jason.decode!(&1.body)["id"], supported))
      assert {:error, %ProviderError{status: 400}} = Mcp.list_tools(url, "t")
      assert [_] = requests({:unsupported, supported})
    end
  end

  # The server changed while iexcat ran. The failed call forgets the
  # protocol, so the next one asks again.
  @tag mcp: [mode: :legacy]
  test "a modern protocol the server no longer speaks is forgotten", %{url: url} do
    :ets.insert(Mcp, {url, :modern})

    assert {:error, %ProviderError{status: 400}} = Mcp.list_tools(url, "t")
    assert :ets.lookup(Mcp, url) == []
    assert {:ok, [_]} = Mcp.list_tools(url, "t")
    assert [{^url, {:legacy, "2025-06-18", _session}}] = :ets.lookup(Mcp, url)
  end

  test "a legacy protocol the server no longer speaks is forgotten", %{url: url} do
    for session <- ["session-old", nil] do
      :ets.insert(Mcp, {url, {:legacy, "2025-06-18", session}})

      assert {:error, %ProviderError{status: 400}} = Mcp.list_tools(url, "t")
      assert :ets.lookup(Mcp, url) == []
      assert {:ok, [_]} = Mcp.list_tools(url, "t")
      assert [{^url, :modern}] = :ets.lookup(Mcp, url)
    end
  end

  # A modern server may answer the old session's id with a 404, then refuse
  # initialize.
  test "a legacy session that can't be renewed is forgotten" do
    url = http(fn _req -> {404, [], ""} end)
    :ets.insert(Mcp, {url, {:legacy, "2025-06-18", "session-old"}})

    assert {:error, %ProviderError{status: 404}} = Mcp.list_tools(url, "t")
    assert Enum.map(requests(:http), &method/1) == ["tools/list", "initialize"]
    assert :ets.lookup(Mcp, url) == []
  end

  test "an error that says nothing about the protocol keeps it" do
    for {status, era} <- [
          {401, :modern},
          {429, :modern},
          {500, :modern},
          {401, {:legacy, "2025-06-18", nil}},
          {500, {:legacy, "2025-06-18", nil}}
        ] do
      url = http({:kept, status, era}, fn _req -> {status, [], ""} end)
      :ets.insert(Mcp, {url, era})
      assert {:error, %ProviderError{status: ^status}} = Mcp.list_tools(url, "t")
      assert :ets.lookup(Mcp, url) == [{url, era}]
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
      assert_receive {:http_request, :mcp, req}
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

    # A 401 says nothing about the protocol: no fallback, then or later.
    assert {:ok, _} = Mcp.call_tool(url, "good", "tavily_search", %{"query" => "q"})
    assert Enum.map(requests(:mcp), &method/1) == ["tools/call", "tools/call"]
  end

  # A rate limit or an empty balance says nothing about the protocol either.
  test "a 402 or 429 on the first request decides nothing" do
    for {status, body, kind} <- [
          {429, ~s({"error":"Too many requests"}), :rate_limited},
          {402, ~s({"error":"Out of credits"}), :quota}
        ] do
      name = {:limited, status}

      url =
        FakeHttp.start(name, fn _req -> {status, [{"content-type", "application/json"}], body} end)

      url = url <> "/mcp"
      Mcp.forget(url)

      for _call <- 1..2 do
        assert {:error, %ProviderError{provider: :tavily, kind: ^kind, status: ^status}} =
                 Mcp.call_tool(url, "t", "tavily_search", %{"query" => "q"})

        assert :ets.lookup(Mcp, url) == []
      end

      # No initialize: each call sent the modern request.
      assert [_, _] = reqs = requests(name)

      for req <- reqs do
        assert req.headers["mcp-protocol-version"] == "2026-07-28"
        assert %{"method" => "tools/call", "params" => %{"_meta" => _}} = Jason.decode!(req.body)
      end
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
    Mcp.forget(url)

    # `provider:` names the provider in the error.
    assert {:error, %ProviderError{provider: :brave, kind: :network} = e} =
             Mcp.call_tool(url, "t", "tavily_search", %{"query" => "q"}, provider: :brave)

    assert ProviderError.message(e) =~ "Couldn't reach Brave Search."
  end

  @tag mcp: [hold: true]
  test "a call held past receive_timeout is :network and the server sees the hang-up",
       %{url: url} do
    assert {:error, %ProviderError{provider: :tavily, kind: :network}} =
             Mcp.call_tool(url, "t", "tavily_search", %{"query" => "q"}, receive_timeout: 100)

    assert_receive {:http_request, :mcp, %{conn: conn}}
    assert_receive {:http_closed, :mcp, ^conn}
  end

  # Mint would put such a header value, token and all, into its error message.
  test "a token a header can't carry is refused without a request", %{url: url} do
    for token <- ["th-one\ntwo", "th-café", ""] do
      assert {:error, %ProviderError{provider: :tavily, kind: :auth, detail: detail}} =
               Mcp.call_tool(url, token, "tavily_search", %{"query" => "q"})

      refute detail =~ "th-"
    end

    assert requests(:mcp) == []
  end

  # An inline server. Ports are reused, so forget what this URL spoke before.
  defp http(name \\ :http, handler) do
    url = FakeHttp.start(name, handler) <> "/mcp"
    Mcp.forget(url)
    url
  end

  defp unsupported(id, supported) do
    error = %{
      code: -32022,
      message: "Unsupported protocol version",
      data: %{supported: supported, requested: "2026-07-28"}
    }

    body = Jason.encode!(%{jsonrpc: "2.0", id: id, error: error})
    {400, [{"content-type", "application/json"}], body}
  end

  defp method(req), do: Jason.decode!(req.body)["method"]
end
