defmodule Iexcat.Providers.TavilyTest do
  # Not async: Iexcat.Mcp caches which protocol each URL speaks node-wide.
  use ExUnit.Case

  alias Iexcat.{Mcp, ProviderError}
  alias Iexcat.Providers.Tavily
  alias Test.{FakeHttp, FakeMcp}

  @results [
    %{
      title: "Best-selling cars of 2026",
      url: "https://cars.test/best",
      content: "The RAV4 led."
    },
    %{title: "Sales by model", url: "https://cars.test/models", content: "Model Y came second."}
  ]

  test "search maps the answer and each result's title, url and snippet" do
    url = mcp(result: fn _args -> {:ok, FakeMcp.tavily_payload("The Toyota RAV4.", @results)} end)

    assert Tavily.search(url, "t", "best-selling car") ==
             {:ok,
              %{
                answer: "The Toyota RAV4.",
                results: [
                  %{
                    title: "Best-selling cars of 2026",
                    url: "https://cars.test/best",
                    snippet: "The RAV4 led."
                  },
                  %{
                    title: "Sales by model",
                    url: "https://cars.test/models",
                    snippet: "Model Y came second."
                  }
                ]
              }}

    assert_receive {:http_request, :mcp, req}
    assert %{"name" => "tavily_search", "arguments" => args} = Jason.decode!(req.body)["params"]

    assert args == %{
             "query" => "best-selling car",
             "max_results" => 5,
             "include_answer" => "basic"
           }
  end

  test "search falls back to structuredContent when the text isn't JSON" do
    url =
      FakeHttp.start(:http, fn req ->
        %{"id" => id} = Jason.decode!(req.body)

        result = %{
          content: [%{type: "text", text: "Answer: The Toyota RAV4."}],
          structuredContent: FakeMcp.tavily_payload("The Toyota RAV4.", @results)
        }

        body = Jason.encode!(%{jsonrpc: "2.0", id: id, result: result})
        {200, [{"content-type", "application/json"}], body}
      end)

    Mcp.forget(url)

    assert {:ok, %{answer: "The Toyota RAV4.", results: [%{snippet: "The RAV4 led."}, _]}} =
             Tavily.search(url, "t", "best-selling car")
  end

  test "check is ready when the server offers tavily_search" do
    assert {:ok, :ready} = Tavily.check(mcp([]), "t")
  end

  test "a server without tavily_search is :not_found" do
    assert {:error,
            %ProviderError{
              provider: :tavily,
              kind: :not_found,
              detail: "tavily_search isn't offered by this server"
            }} = Tavily.check(mcp(tools: ["tavily_extract"]), "t")
  end

  # Ports are reused between tests, so forget what this URL spoke before.
  defp mcp(opts) do
    url = FakeMcp.start(:mcp, opts)
    Mcp.forget(url)
    url
  end
end
