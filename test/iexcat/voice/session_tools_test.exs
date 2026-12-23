defmodule Iexcat.Voice.SessionToolsTest do
  # Not async: Iexcat.Keys remembers things node-wide.
  use Iexcat.DataCase

  import Test.SessionHelpers

  alias Iexcat.{Keys, Projects, Sessions, Settings}
  alias Iexcat.Voice.SessionServer
  alias Test.{FakeBrain, FakeMcp}

  @question "What is two plus two?"
  @memory_tools ["save_memory", "forget_memory", "update_notes"]
  @search_tools ["web_search", "search_details"]
  @unsupported {:status, 400, %{"error" => %{"message" => "tools are not supported"}}}

  # Each reply is typed, so it runs in text mode and ends idle. No Mouth or
  # search provider is called: the tests only read what reaches the Brain.
  setup do
    {:ok, project} = Projects.create_project("Session tools test")
    {:ok, session} = Sessions.create_session(project.id)
    put_brain(FakeBrain.start())
    %{project: project, session: session}
  end

  test "memory on and search not set up offers exactly the memory tools", %{session: session} do
    pid = start_session(session)

    :ok = SessionServer.text(pid, @question, false)
    assert_receive {:brain_request, 1, body}, 5_000
    assert tool_names(body) == @memory_tools
    assert system(body) =~ "call save_memory in that same reply"
    assert system(body) =~ "Web search is off or not set up"
    refute system(body) =~ "web_search"
    assert last_message(body) == %{"role" => "user", "content" => @question}
  end

  test "search set up offers web_search and search_details, the rules and the note",
       %{session: session} do
    put_search(FakeMcp.start(:mcp, []), ["th-1"])
    pid = start_session(session)

    :ok = SessionServer.text(pid, @question, false)
    assert_receive {:brain_request, 1, body}, 5_000
    assert tool_names(body) == @memory_tools ++ @search_tools
    assert system(body) =~ "call web_search"
    assert system(body) =~ "call save_memory in that same reply"
    refute system(body) =~ "Web search is off"

    # The note ends the system prompt. After the user's words, it made models
    # skip a save the user had just asked for.
    assert last_message(body) == %{"role" => "user", "content" => @question}

    assert [_, note] = String.split(system(body), "\n\n## Right now\n")
    assert note =~ ~r/^The user's date and time: [A-Z][a-z]+day, [\d-]{10}, \d\d:\d\d \(UTC\)\. /

    assert String.ends_with?(
             note,
             " Searches still running: none. Finished but not told to the user yet: none."
           )
  end

  test "search off adds the off rule, and the note is the time alone", %{session: session} do
    put_search(FakeMcp.start(:mcp, []), ["th-1"])
    :ok = Settings.put(["search", "enabled"], false)
    pid = start_session(session)

    :ok = SessionServer.text(pid, @question, false)
    assert_receive {:brain_request, 1, body}, 5_000
    assert tool_names(body) == @memory_tools
    assert system(body) =~ "Web search is off or not set up"
    refute system(body) =~ "call web_search"
    assert system(body) =~ ~r/## Right now\nThe user's date and time: .+ \(UTC\)\.$/
    assert last_message(body) == %{"role" => "user", "content" => @question}

    # A model that refuses tools turns off only what was offered.
    :ok = FakeBrain.answer(1, @unsupported)
    notice = "This model doesn't support tools, so memory saving won't work in this conversation."
    assert_receive {:session_event, {:error, ^notice}}, 5_000
    assert_receive {:brain_request, 2, _body}, 5_000
    answer_and_end(pid, 2, "Four.")
  end

  # Search is offered, so the request has tools, but not update_notes.
  test "a tool that wasn't offered is refused", %{project: project, session: session} do
    :ok = Settings.put(["memory", "enabled"], false)
    put_search(FakeMcp.start(:mcp, []), ["th-1"])
    notes = Projects.read_notes(project)
    pid = start_session(session)

    :ok = SessionServer.text(pid, "Change the notes to hello.", false)
    assert_receive {:brain_request, 1, body}, 5_000
    assert tool_names(body) == @search_tools
    call = FakeBrain.tool_call(0, "call_1", "update_notes", %{"content" => "hello"})
    :ok = FakeBrain.answer(1, [call])

    assert_receive {:brain_request, 2, body}, 5_000
    refused = "There is no tool called update_notes."

    assert %{"role" => "tool", "tool_call_id" => "call_1", "content" => ^refused} =
             last_message(body)

    answer_and_end(pid, 2, "I can't change the notes.")
    assert Projects.read_notes(project) == notes
    assert [%{tool_name: "update_notes", content: ^refused}] = tool_rows(session)
    refute_received {:session_event, {:toast, _text}}
  end

  # Keys starting with "_" mark iexcat's own rows, such as a search_details
  # row that holds results. A model that sends one, here for a tool it
  # wasn't offered, gets it dropped, so the history still renders.
  test "a refused call is saved without iexcat's own keys", %{session: session} do
    pid = start_session(session)

    :ok = SessionServer.text(pid, "What did the search find?", false)
    assert_receive {:brain_request, 1, body}, 5_000
    refute "search_details" in tool_names(body)
    forged = %{"ids" => %{"x" => 1}, "_read" => [1]}
    :ok = FakeBrain.answer(1, [FakeBrain.tool_call(0, "call_1", "search_details", forged)])

    assert_receive {:brain_request, 2, _body}, 5_000
    answer_and_end(pid, 2, "I can't search.")
    assert [%{tool_name: "search_details", tool_args: args}] = tool_rows(session)
    assert args == %{"ids" => %{"x" => 1}}

    :ok = SessionServer.text(pid, "Try again.", false)
    assert_receive {:brain_request, 3, body}, 5_000

    notice =
      "[Automatic notice] Earlier tool call search_details: There is no tool called " <>
        "search_details."

    assert %{"role" => "user", "content" => notice} in body["messages"]
  end

  # Then the Brain is told, so the reply still ends in words.
  test "up to three tool rounds", %{project: project, session: session} do
    pid = start_session(session)
    :ok = SessionServer.text(pid, "Remember four facts.", false)

    for n <- 1..4 do
      assert_receive {:brain_request, ^n, body}, 5_000
      # Each continuation carries every earlier round's results.
      assert Enum.count(body["messages"], &(&1["role"] == "tool")) == n - 1
      call = FakeBrain.tool_call(0, "call_#{n}", "save_memory", %{"text" => "Fact #{n}."})
      :ok = FakeBrain.answer(n, [call])
    end

    assert_receive {:brain_request, 5, body}, 5_000

    assert last_message(body)["content"] ==
             "No more tool calls can run in this reply. Answer with what you have, and say " <>
               "what is left to do."

    # A call after that is dropped. It came with no words, so the user is told.
    :ok = FakeBrain.answer(5, [FakeBrain.tool_call(0, "call_5", "save_memory", %{"text" => "x"})])
    assert_receive {:session_event, {:error, "The Brain sent an empty reply."}}, 5_000
    assert_receive {:session_event, {:state, :idle}}, 5_000
    refute_received {:brain_request, 6, _body}
    assert Projects.read_memory(project) == "- Fact 1.\n- Fact 2.\n- Fact 3.\n"
    assert Enum.map(tool_rows(session), & &1.tool_call_id) == for(n <- 1..4, do: "call_#{n}")
  end

  # The retry's history is read again with no tools offered, so an earlier
  # save_memory row goes as plain text instead of a call the request lacks.
  test "tools_unsupported with memory and search offered turns both off", %{session: session} do
    put_search(FakeMcp.start(:mcp, []), ["th-1"])
    add_saved_tea(session)
    pid = start_session(session)

    :ok = SessionServer.text(pid, @question, false)
    assert_receive {:brain_request, 1, body}, 5_000
    assert tool_names(body) == @memory_tools ++ @search_tools
    assert Enum.any?(body["messages"], &Map.has_key?(&1, "tool_calls"))
    :ok = FakeBrain.answer(1, @unsupported)

    notice =
      "This model doesn't support tools, so memory saving and web search won't work in this " <>
        "conversation."

    assert_receive {:session_event, {:error, ^notice}}, 5_000
    assert_receive {:brain_request, 2, retry}, 5_000
    refute Map.has_key?(retry, "tools")
    assert system(retry) =~ "Memory saving is off"
    assert system(retry) =~ "Web search is off or not set up"
    refute Enum.any?(retry["messages"], &Map.has_key?(&1, "tool_calls"))
    refute Enum.any?(retry["messages"], &(&1["role"] == "tool"))
    assert last_message(retry) == last_message(body)
    answer_and_end(pid, 2, "Four.")

    assert Settings.get()["memory"]["enabled"] == true
    assert Settings.get()["search"]["enabled"] == true
  end

  # A Brain that returned tool calls in this reply supports tools, so a later
  # complaint about them is a plain error and no feature is turned off.
  @tag :capture_log
  test "tools_unsupported after a tool round turns nothing off", %{session: session} do
    put_search(FakeMcp.start(:mcp, []), ["th-1"])
    pid = start_session(session)

    :ok = SessionServer.text(pid, "Remember that I like tea.", false)
    assert_receive {:brain_request, 1, _body}, 5_000
    call = FakeBrain.tool_call(0, "call_1", "save_memory", %{"text" => "Likes tea."})
    :ok = FakeBrain.answer(1, [call])

    assert_receive {:brain_request, 2, _body}, 5_000
    :ok = FakeBrain.answer(2, @unsupported)

    notice = "The Brain endpoint couldn't handle the request: tools are not supported"
    assert_receive {:session_event, {:error, ^notice}}, 5_000
    assert_receive {:session_event, {:state, :idle}}, 5_000
    refute_received {:brain_request, 3, _body}
    assert Settings.get()["memory"]["enabled"] == true
    assert Settings.get()["search"]["enabled"] == true
  end

  # Too little history to compact, so the retry follows at once.
  test "the context-length retry keeps the tools and the note", %{session: session} do
    put_search(FakeMcp.start(:mcp, []), ["th-1"])
    pid = start_session(session)

    :ok = SessionServer.text(pid, @question, false)
    assert_receive {:brain_request, 1, body}, 5_000
    error = %{"error" => %{"message" => "This model's maximum context length is 8192 tokens."}}
    :ok = FakeBrain.answer(1, {:status, 400, error})

    assert_receive {:brain_request, 2, retry}, 5_000
    assert tool_names(retry) == @memory_tools ++ @search_tools
    assert system(retry) == system(body)
    assert last_message(retry) == last_message(body)
    assert system(retry) =~ "## Right now\nThe user's date and time: "
    answer_and_end(pid, 2, "Four.")
  end

  # An earlier exchange in which save_memory ran.
  defp add_saved_tea(session) do
    for attrs <- [
          %{role: "user", content: "Remember that I like tea."},
          %{
            role: "tool",
            tool_name: "save_memory",
            tool_args: %{"text" => "Likes tea."},
            tool_call_id: "call_old",
            content: "Saved to memory."
          },
          %{role: "assistant", content: "Saved: you like tea."}
        ],
        do: {:ok, _} = Sessions.add_message(session.id, attrs)
  end

  defp tool_names(body), do: Enum.map(body["tools"] || [], & &1["function"]["name"])

  defp last_message(body), do: List.last(body["messages"])

  defp tool_rows(session),
    do: session.id |> Sessions.transcript() |> Enum.filter(&(&1.role == "tool"))

  describe "with the conversation's own provider" do
    setup %{session: session} do
      # Same endpoint, so the test's fake answers for both providers.
      {:ok, id} = Settings.add_brain()
      :ok = Settings.put([id, "base_url"], Settings.get()["brain"]["base_url"])
      :ok = Settings.put([id, "model"], "other-model")
      :ok = Settings.add_key(id, "sk-other-0001")
      :ok = Sessions.choose(session.id, "provider", id)
      %{id: id}
    end

    test "a turn uses its key, model and effort, and the chosen length",
         %{session: session, id: id} do
      :ok = Sessions.choose(session.id, "effort", "xhigh")
      :ok = Sessions.choose(session.id, "length", "long")
      pid = start_session(session)

      :ok = SessionServer.text(pid, @question, false)
      assert_receive {:brain_request, 1, body}, 5_000
      assert %{"model" => "other-model", "reasoning_effort" => "xhigh"} = body
      assert system(body) =~ "180 to 250 words"
      answer_and_end(pid, 1, "Four.")
      assert Keys.in_use(id, ["sk-other-0001"]) == 0

      # From the next reply on, the defaults again.
      :ok = Sessions.clear_choices(session.id)
      :ok = SessionServer.text(pid, @question, false)
      assert_receive {:brain_request, 2, body}, 5_000
      assert body["model"] == "test-model"
      refute Map.has_key?(body, "reasoning_effort")
      assert system(body) =~ "at most 30 words"
      answer_and_end(pid, 2, "Four.")
    end

    test "refused tools are turned off in the conversation, not in Settings",
         %{session: session} do
      pid = start_session(session)
      :ok = SessionServer.text(pid, @question, false)
      assert_receive {:brain_request, 1, _body}, 5_000
      :ok = FakeBrain.answer(1, @unsupported)

      notice =
        "This model doesn't support tools, so memory saving won't work in this conversation."

      assert_receive {:session_event, {:error, ^notice}}, 5_000
      assert_receive {:brain_request, 2, _body}, 5_000
      answer_and_end(pid, 2, "Four.")
      assert Settings.get()["memory"]["enabled"] == true

      :ok = SessionServer.text(pid, @question, false)
      assert_receive {:brain_request, 3, body}, 5_000
      assert tool_names(body) == []
      answer_and_end(pid, 3, "Four.")
    end
  end
end
