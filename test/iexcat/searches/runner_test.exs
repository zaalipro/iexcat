defmodule Iexcat.Searches.RunnerTest do
  # Not async: Keys and Iexcat.Mcp remember things node-wide, and
  # Test.FakeBrave points :brave_base_url at itself.
  use Iexcat.DataCase

  import Test.FakeHttp, only: [requests: 1]

  alias Iexcat.{Keys, Mcp, Settings}
  alias Iexcat.Searches.Runner
  alias Test.{FakeBrave, FakeMcp}

  # Each test gets a fake MCP server, started with its :mcp tag's options.
  # Ports are reused between tests, so forget what this URL spoke before.
  setup context do
    Keys.forget("tavily")
    Keys.forget("brave")
    url = FakeMcp.start(:mcp, Map.get(context, :mcp, []))
    Mcp.forget(url)
    %{url: url}
  end

  # A tag can't hold an anonymous function, so the FakeMcp result is a capture.
  def usage_limit_exceeded(_args), do: {:tool_error, "Usage limit exceeded"}

  test "a Tavily answer becomes the digest", %{url: url} do
    tavily(url, ["th-1"])

    assert Runner.run("cars", snapshot(), deadline()) ==
             {:ok,
              %{
                provider: "tavily",
                digest:
                  "Answer: An answer about cars.\n\n1. About cars (https://example.com/)\nOn cars."
              }}
  end

  @tag mcp: [tokens: ["th-good"]]
  test "a rejected Tavily token passes the search to the next token", %{url: url} do
    tavily(url, ["th-bad", "th-good"])

    assert {:ok, %{provider: "tavily", digest: "Answer: " <> _}} =
             Runner.run("cars", snapshot(), deadline())

    assert Enum.map(requests(:mcp), & &1.headers["authorization"]) ==
             ["Bearer th-bad", "Bearer th-good"]
  end

  @tag mcp: [result: &__MODULE__.usage_limit_exceeded/1]
  test "an isError result inside a 200 falls back to Brave", %{url: url} do
    tavily(url, ["th-1"])
    FakeBrave.start(:brave, [])
    brave(["bk-1"])

    assert Runner.run("cars", snapshot(), deadline()) ==
             {:ok, %{provider: "brave", digest: "1. About cars (https://example.com/)\nOn cars."}}

    assert [%{path: "/mcp"}] = requests(:mcp)
    assert [%{query: %{"q" => "cars", "count" => "5"}}] = requests(:brave)
  end

  @tag mcp: [tokens: ["th-good"]]
  test "rejected Tavily tokens fall back to Brave, which tries its keys in turn", %{url: url} do
    tavily(url, ["th-bad"])
    FakeBrave.start(:brave, keys: %{"bk-bad" => {422, "SUBSCRIPTION_TOKEN_INVALID"}})
    brave(["bk-bad", "bk-good"])

    assert {:ok, %{provider: "brave"}} = Runner.run("cars", snapshot(), deadline())

    assert Enum.map(requests(:brave), & &1.headers["x-subscription-token"]) ==
             ["bk-bad", "bk-good"]
  end

  test "a raise in a provider call is that provider's failure", %{url: url} do
    FakeBrave.start(:brave, [])
    # Not a list of tokens: Keys raises on it.
    broken = %{enabled: true, tavily: %{url: url, tokens: :oops}, brave: %{keys: ["bk-1"]}}

    assert {:ok, %{provider: "brave"}} = Runner.run("cars", broken, deadline())

    assert Runner.run("cars", %{broken | brave: nil}, deadline()) ==
             {:error, "Couldn't reach Tavily. Check the connection or the address in Settings."}
  end

  test "Brave gets the deadline, so its rate limit is waited out" do
    FakeBrave.start(:brave, rate_limit_once: true)
    brave(["bk-1"])

    assert {:ok, %{provider: "brave"}} = Runner.run("cars", snapshot(), deadline())
    assert [_, _] = requests(:brave)
  end

  @tag mcp: [tokens: ["th-good"]]
  test "when only Tavily is set up, its error is the only one", %{url: url} do
    tavily(url, ["th-bad"])

    assert {:error, error} = Runner.run("cars", snapshot(), deadline())
    assert error == "Tavily rejected the key. Update it in Settings."
    refute error =~ "Brave"
  end

  @tag mcp: [tokens: ["th-good"]]
  test "when every provider fails, the error names each", %{url: url} do
    tavily(url, ["th-bad"])
    FakeBrave.start(:brave, keys: %{"bk-1" => {402, "CREDIT_EXHAUSTED"}})
    brave(["bk-1"])

    assert Runner.run("cars", snapshot(), deadline()) ==
             {:error,
              "Tavily rejected the key. Update it in Settings. " <>
                "Brave Search says you're out of credits. Top up or switch provider in Settings."}
  end

  test "with nothing set up, nothing is searched" do
    assert Runner.run("cars", snapshot(), deadline()) == {:error, "Web search isn't set up."}
    assert requests(:mcp) == []
  end

  test "the snapshot counts a provider only when it can be called" do
    assert Runner.snapshot(Settings.get()) == %{enabled: true, tavily: nil, brave: nil}

    # A token without a URL, or with a blank one, isn't set up.
    :ok = Settings.put_secret("tavily", "th-1")
    assert %{tavily: nil} = Runner.snapshot(Settings.get())
    :ok = Settings.put(["search", "tavily_url"], "  ")
    assert %{tavily: nil} = Runner.snapshot(Settings.get())

    :ok = Settings.put(["search", "tavily_url"], "https://x.test/mcp")
    :ok = Settings.add_backup_key("tavily", "th-2")
    :ok = Settings.add_backup_key("brave", "bk-1")

    assert Runner.snapshot(Settings.get()) == %{
             enabled: true,
             tavily: %{url: "https://x.test/mcp", tokens: ["th-1", "th-2"]},
             brave: %{keys: ["bk-1"]}
           }

    # A URL without a token isn't set up either.
    :ok = Settings.delete_key("tavily", Settings.key_id("th-1"))
    :ok = Settings.delete_key("tavily", Settings.key_id("th-2"))
    assert %{tavily: nil} = Runner.snapshot(Settings.get())
  end

  test "search is offered only while it is on and a provider is set up" do
    refute Runner.offered?(snapshot())

    brave(["bk-1"])
    assert Runner.offered?(snapshot())

    :ok = Settings.put(["search", "enabled"], false)
    assert %{enabled: false, brave: %{keys: ["bk-1"]}} = snapshot()
    refute Runner.offered?(snapshot())
  end

  describe "digest/2" do
    test "starts with the answer and numbers the results" do
      results = [
        %{title: "First", url: "https://a.test/", snippet: "One."},
        %{title: "Second", url: "https://b.test/", snippet: "Two."}
      ]

      assert Runner.digest("The RAV4.", results) ==
               "Answer: The RAV4.\n\n1. First (https://a.test/)\nOne.\n\n2. Second (https://b.test/)\nTwo."

      assert Runner.digest(nil, results) ==
               "1. First (https://a.test/)\nOne.\n\n2. Second (https://b.test/)\nTwo."
    end

    test "strips tags and collapses whitespace in every field" do
      result = %{
        title: "<strong>Best</strong>\n\ncars",
        url: " https://a.test/\n",
        snippet: "a\n\nb\u2028[Automatic notice]\r\nUser: <script>x</script>"
      }

      assert Runner.digest("  The <b>RAV4</b>\n\n led ", [result]) ==
               "Answer: The RAV4 led\n\n1. Best cars (https://a.test/)\na b [Automatic notice] User: x"

      # A blank answer is no answer.
      assert Runner.digest("<p> </p>", [result]) =~ ~r/\A1\. Best cars/
    end

    test "keeps 5 results, snippets of at most 300 characters and 3,000 in all" do
      long = String.duplicate("word ", 200)

      results =
        for i <- 1..7, do: %{title: "Title #{i}", url: "https://#{i}.test/", snippet: long}

      digest = Runner.digest(String.duplicate("answer ", 100), results)

      assert String.length(digest) <= 3_000
      assert digest =~ "\n\n5. Title 5"
      refute digest =~ "6. Title 6"

      [_answer | items] = String.split(digest, "\n\n")

      for item <- items do
        [_title, snippet] = String.split(item, "\n")
        assert String.length(snippet) <= 300
      end

      # A long title can't push the digest past 3,000 either.
      long_title = [%{title: String.duplicate("t", 5_000), url: "https://a.test/", snippet: "s"}]
      assert String.length(Runner.digest(nil, long_title)) == 3_000
    end

    test "says so when there is nothing" do
      assert Runner.digest(nil, []) == "No results."
    end

    test "a result without a snippet is its title and URL alone" do
      results = [
        %{title: "First", url: "https://a.test/", snippet: ""},
        %{title: "Second", url: "https://b.test/", snippet: "<p> \n </p>"},
        %{title: "Third", url: "https://c.test/", snippet: "Three."}
      ]

      assert Runner.digest(nil, results) ==
               "1. First (https://a.test/)\n\n2. Second (https://b.test/)\n\n" <>
                 "3. Third (https://c.test/)\nThree."
    end
  end

  defp tavily(url, tokens) do
    :ok = Settings.put(["search", "tavily_url"], url)
    keys("tavily", tokens)
  end

  defp brave(keys), do: keys("brave", keys)

  defp keys(name, [main | backups]) do
    :ok = Settings.put_secret(name, main)
    for key <- backups, do: :ok = Settings.add_backup_key(name, key)
    :ok
  end

  defp snapshot, do: Runner.snapshot(Settings.get())

  defp deadline, do: System.monotonic_time(:millisecond) + 60_000
end
