defmodule Iexcat.Searches.LiveTest do
  # Real searches, one per test, each run only when its keys are set
  # (test/test_helper.exs): :tavily_mcp needs TAVILY_MCP_URL and
  # TAVILY_HIKARI_TOKEN, :brave needs BRAVE_API_KEY. The snapshot is built
  # from them alone, so the stored settings play no part.
  # Not async: Keys and Iexcat.Mcp remember things node-wide.
  use ExUnit.Case

  alias Iexcat.Searches.Runner

  @query "Elixir programming language"

  @tag :tavily_mcp
  test "the hikari proxy answers a search" do
    tavily = %{
      url: System.fetch_env!("TAVILY_MCP_URL"),
      tokens: [System.fetch_env!("TAVILY_HIKARI_TOKEN")]
    }

    assert {:ok, %{provider: "tavily", digest: "Answer: " <> _ = digest}} =
             Runner.run(@query, %{enabled: true, tavily: tavily, brave: nil}, deadline())

    assert digest =~ ~r/^1\. .*\(https?:\/\//m
  end

  @tag :brave
  test "Brave answers a search" do
    brave = %{keys: [System.fetch_env!("BRAVE_API_KEY")]}

    assert {:ok, %{provider: "brave", digest: digest}} =
             Runner.run(@query, %{enabled: true, tavily: nil, brave: brave}, deadline())

    assert digest =~ ~r/^1\. .*\(https?:\/\//m
  end

  defp deadline, do: System.monotonic_time(:millisecond) + 60_000
end
