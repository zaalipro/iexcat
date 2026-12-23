defmodule IexcatWeb.ActivityTest do
  use ExUnit.Case, async: true

  alias Iexcat.Searches.Runner
  alias Iexcat.Sessions.Message
  alias IexcatWeb.Activity

  test "one entry for each thing said or done" do
    messages = [
      message(1, "user", "Look up the best-selling car\nand the weather."),
      # The call that started the searches, and one that read their results.
      tool(2, "web_search", %{"_searching" => ["best-selling car", "weather"]}, "Search 1."),
      message(3, "assistant", " "),
      event(4, "best-selling car", false, "The RAV4 sold best."),
      event(5, "weather", true, "Tavily: out of credits."),
      tool(6, "search_details", %{"ids" => [1]}, "The RAV4 sold best."),
      tool(7, "save_memory", %{"text" => "Likes green."}, "Saved to memory."),
      tool(8, "save_memory", %{}, "The text is missing."),
      tool(9, "update_notes", %{"content" => "# Notes"}, "Notes updated."),
      tool(10, "update_notes", %{"content" => 42}, "content must be text."),
      tool(13, "forget_memory", %{"lines" => ["Likes red.", "12345"]}, "Removed from memory."),
      tool(14, "forget_memory", %{"lines" => ["Likes red."]}, "Nothing was changed."),
      tool(
        15,
        "forget_memory",
        %{"lines" => ["Likes red."], "replacement" => " Likes blue. "},
        "Corrected in memory."
      ),
      message(11, "assistant", "The RAV4."),
      %{message(12, "assistant", "It sold") | interrupted: true}
    ]

    assert Enum.map(
             Activity.entries(messages, nil),
             &{&1.id, &1.kind, &1.group, &1.label, &1.line}
           ) ==
             [
               {"msg-1", :you, :talk, "You said",
                "Look up the best-selling car\nand the weather."},
               {"msg-4", :search, :searches, "Search finished", "best-selling car"},
               {"msg-5", :failed, :searches, "Search failed", "weather"},
               {"msg-7", :saved, :saved, "Saved to memory", "Likes green."},
               {"msg-8", :failed, :saved, "Memory not saved", "Memory not saved"},
               {"msg-9", :notes, :saved, "Notes updated", "Notes updated"},
               {"msg-10", :failed, :saved, "Notes not updated", "Notes not updated"},
               {"msg-13", :forgotten, :saved, "Forgotten", "Likes red.\n12345"},
               {"msg-14", :failed, :saved, "Memory not changed", "Memory not changed"},
               {"msg-15", :saved, :saved, "Memory corrected", "Likes blue."},
               {"msg-11", :answer, :talk, "Answered", "The RAV4."},
               {"msg-12", :answer, :talk, "Stopped", "It sold"}
             ]
  end

  test "a line is cut, and the text is whole" do
    text = String.duplicate("word ", 1_000) <> "\n\nend"
    assert [entry] = Activity.entries([message(1, "assistant", text)], nil)
    assert entry.text == text
    assert String.length(entry.line) == 200
  end

  test "a search without results says so" do
    messages = [event(1, "x", false, Runner.digest(nil, [])), event(2, "car", false, "The RAV4.")]
    assert [%{note: "Nothing found."}, %{note: nil}] = Activity.entries(messages, nil)
  end

  test "the summary follows the messages it replaced" do
    messages = [%{message(1, "user", "Hi.") | compacted: true}, message(2, "user", "And now?")]

    assert [%{id: "msg-1"}, summary, %{id: "msg-2"}] = Activity.entries(messages, "They said hi.")
    assert %{id: "msg-summary", kind: :summary, text: "They said hi."} = summary

    assert [_, _] = Activity.entries(messages, nil)
    assert [_] = Activity.entries([message(2, "user", "And now?")], "They said hi.")
  end

  defp message(id, role, content),
    do: %Message{id: id, role: role, content: content, inserted_at: ~U[2026-12-22 10:00:00Z]}

  defp tool(id, name, args, content),
    do: %{message(id, "tool", content) | tool_name: name, tool_args: args}

  defp event(id, query, failed?, content) do
    args = %{"query" => query, "search_id" => id, "failed" => failed?}
    %{message(id, "event", content) | tool_name: "web_search", tool_args: args}
  end
end
