defmodule IexcatWeb.WorkspaceComponentsTest do
  use ExUnit.Case, async: true

  alias Iexcat.Sessions.Message
  alias IexcatWeb.WorkspaceComponents

  test "transcript rows show searches as notes and leave out their tool rows" do
    user = %Message{id: 1, role: "user", content: "Look up the best-selling car and the weather."}

    answer = %Message{
      id: 11,
      role: "assistant",
      content: "About the best-selling car: the RAV4.",
      web: true
    }

    rows = [
      user,
      web_search(2, ["best-selling car", "the weather"]),
      web_search(3, ["the weather"]),
      web_search(4, []),
      event(6, "best-selling car", false, "The RAV4 sold best."),
      event(7, "weather", true, "Tavily: out of credits."),
      tool(8, "search_details", %{"ids" => [7], "_read" => [7]}, "The RAV4 sold best."),
      tool(9, "search_details", %{"ids" => [9]}, "There is no search 9 in this conversation."),
      tool(10, "save_memory", %{"text" => "Likes green."}, "Saved to memory."),
      answer
    ]

    assert WorkspaceComponents.transcript_rows(rows, nil) == [
             {:msg, user},
             {:note, 2, "hero-magnifying-glass",
              "Searching the web: best-selling car; the weather"},
             {:note, 3, "hero-magnifying-glass", "Searching the web: the weather"},
             {:note, 6, "hero-magnifying-glass", "Search result: best-selling car"},
             {:note, 7, "hero-magnifying-glass", "Search failed: weather"},
             {:note, 10, "hero-bookmark", "Saved to memory"},
             {:msg, answer}
           ]
  end

  # A web_search row; `searching` holds the queries it started or found running.
  defp web_search(id, searching) do
    args = %{"queries" => ["asked for"], "say" => "Looking.", "_searching" => searching}
    tool(id, "web_search", args, "Search #{id}.")
  end

  defp event(id, query, failed?, content) do
    args = %{"query" => query, "search_id" => id, "failed" => failed?}
    %Message{id: id, role: "event", tool_name: "web_search", tool_args: args, content: content}
  end

  defp tool(id, name, args, content),
    do: %Message{id: id, role: "tool", tool_name: name, tool_args: args, content: content}
end
