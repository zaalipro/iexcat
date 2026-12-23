defmodule Iexcat.Voice.ToolsTest do
  use Iexcat.DataCase

  alias Iexcat.{Projects, Sessions}
  alias Iexcat.Voice.{Prompt, Tools}

  # One phrase of each prompt rule.
  @memory_rule "call save_memory in that same reply"
  @memory_off "Memory saving is off"
  @search_rule "call web_search"
  @search_off "Web search is off or not set up"
  @delivery "You are now answering a web search"

  setup do
    {:ok, project} = Projects.create_project("Skincare hooks")
    %{project: project}
  end

  test "save_memory tool appends to MEMORY.md and returns a toast", %{project: project} do
    Phoenix.PubSub.subscribe(Iexcat.PubSub, "project:#{project.id}")
    assert "save_memory" in Enum.map(Tools.definitions(), & &1.name)

    assert {:ok, result, "Saved to memory: posts go out at 6pm"} =
             Tools.run(project, "save_memory", %{"text" => "posts go out at 6pm"})

    assert is_binary(result)
    assert Projects.read_memory(project) == "- posts go out at 6pm\n"
    assert_receive {:project_files_changed, _, :memory}
  end

  # "Save 12345" can come back as {"text": 12345}, which used to fail the save.
  test "save_memory keeps a number sent as a JSON number", %{project: project} do
    assert {:ok, _result, "Saved to memory: 12345"} =
             Tools.run(project, "save_memory", %{"text" => 12345})

    assert Projects.read_memory(project) == "- 12345\n"
  end

  test "forget_memory removes the lines that say it, and only those", %{project: project} do
    :ok =
      Projects.write_memory(
        project,
        "# Tea\n\n- Likes green tea\n- 12345\n* Has a cat\nNo bullet\n"
      )

    Phoenix.PubSub.subscribe(Iexcat.PubSub, "project:#{project.id}")

    # With its bullet or without, in any case, and a number as a number.
    assert {:ok, "Removed from memory.", "Forgot: - likes green tea, 12345, No bullet"} =
             Tools.run(project, "forget_memory", %{
               "lines" => ["- likes green tea", 12345, "No bullet"]
             })

    assert Projects.read_memory(project) == "# Tea\n\n* Has a cat\n"
    assert_receive {:project_files_changed, _, :memory}
  end

  test "a correction takes the place of the old lines in one call", %{project: project} do
    memory = "- Has a cat\n- Likes green\n- Likes tea\n- Loves green\n"
    :ok = Projects.write_memory(project, memory)
    correct = &Tools.run(project, "forget_memory", %{"lines" => &1, "replacement" => &2})

    assert {:error, _} = correct.(["Likes red"], "Likes blue")
    # Else the old line would go and the new one with it.
    assert {:error, _} = correct.(["Likes green"], ["Likes blue"])
    assert Projects.read_memory(project) == memory

    assert {:ok, "Corrected in memory.", "Memory corrected: - Likes blue"} =
             correct.(["Likes green", "Loves green"], " - Likes blue ")

    assert Projects.read_memory(project) == "- Has a cat\n- Likes blue\n- Likes tea\n"

    # A number is one, and an empty replacement is none.
    assert {:ok, "Corrected in memory.", _toast} = correct.(["Has a cat"], 12345)
    assert {:ok, "Removed from memory.", "Forgot: Likes tea"} = correct.(["Likes tea"], " ")
    assert Projects.read_memory(project) == "- 12345\n- Likes blue\n"
  end

  test "forget_memory removes nothing when a line isn't there", %{project: project} do
    memory = "- Likes green tea\n\n- Has a cat\n"
    :ok = Projects.write_memory(project, memory)

    for missing <- ["green tea", "Has a dog", "", "-"] do
      assert {:error, reason} =
               Tools.run(project, "forget_memory", %{"lines" => ["Has a cat", missing]})

      assert reason =~ "Nothing was changed: MEMORY.md has no line \"#{missing}\"."
    end

    for args <- [%{}, %{"lines" => []}, %{"lines" => "Has a cat"}, %{"lines" => [%{}]}],
        do: assert({:error, _} = Tools.run(project, "forget_memory", args))

    assert Projects.read_memory(project) == memory
  end

  test "update_notes replaces AGENTS.md", %{project: project} do
    Phoenix.PubSub.subscribe(Iexcat.PubSub, "project:#{project.id}")
    content = "# Skincare hooks\n\nOpen with the result, then the routine.\n"

    assert {:ok, result, "Notes updated"} =
             Tools.run(project, "update_notes", %{"content" => content})

    assert is_binary(result)
    assert Projects.read_notes(project) == content
    assert_receive {:project_files_changed, _, :notes}
  end

  test "prompt includes notes, memory and summary in order", %{project: project} do
    :ok = Projects.write_notes(project, "# Skincare hooks\n\nNOTES-MARKER\n")
    :ok = Projects.append_memory(project, "MEMORY-MARKER")
    {:ok, session} = Sessions.create_session(project.id)
    :ok = Sessions.compact(session.id, [], "SUMMARY-MARKER")
    session = Sessions.get_session!(session.id)

    system = Prompt.system(project, session, :voice, note: "NOTE-MARKER")

    positions =
      for part <- [
            "save_memory",
            "## Project notes (AGENTS.md)\n",
            "NOTES-MARKER",
            "## Memory (MEMORY.md)\n",
            "MEMORY-MARKER",
            "## Earlier in this conversation\n",
            "SUMMARY-MARKER",
            "## Answer length\n",
            "## Right now\nNOTE-MARKER"
          ] do
        assert {pos, _} = :binary.match(system, part)
        pos
      end

    assert positions == Enum.sort(positions)

    {:ok, fresh} = Sessions.create_session(project.id)

    system = Prompt.system(project, fresh)
    refute system =~ "## Earlier in this conversation"
    refute system =~ "## Right now"
  end

  test "the search tools are offered on their own; definitions/0 stays the memory tools" do
    assert Enum.map(Tools.definitions(), & &1.name) == ~w(save_memory forget_memory update_notes)
    assert [web_search, search_details] = Tools.search()

    assert %{name: "web_search", description: description, parameters: parameters} = web_search
    assert description =~ "search the web"
    assert parameters["required"] == ["queries", "say"]

    # A list: a model limited to one tool call per response can still ask for
    # several searches at once.
    assert %{"type" => "array", "items" => %{"type" => "string"}, "description" => description} =
             parameters["properties"]["queries"]

    assert description =~ "one query for each thing"
    assert description =~ "Never two queries for the same thing"

    assert %{"type" => "string"} = parameters["properties"]["say"]

    assert %{name: "search_details", parameters: parameters} = search_details
    assert parameters["required"] == ["ids"]

    assert %{"type" => "array", "items" => %{"type" => "integer"}} =
             parameters["properties"]["ids"]
  end

  # The rules always match the tools sent: one rule per feature, either
  # how to use its tools or that it is off.
  test "the prompt's rules follow the tools offered", %{project: project} do
    {:ok, session} = Sessions.create_session(project.id)
    memory = ~w(save_memory update_notes)
    search = ~w(web_search search_details)

    for {tools, has, lacks} <- [
          {memory ++ search, [@memory_rule, @search_rule], [@memory_off, @search_off]},
          {search, [@memory_off, @search_rule], ["save_memory", @search_off]},
          {memory, [@memory_rule, @search_off], [@memory_off, @search_rule]},
          {[], [@memory_off, @search_off], ["save_memory", "web_search"]}
        ],
        mode <- [:voice, :text] do
      system = Prompt.system(project, session, mode, tools: tools)
      for text <- has, do: assert(system =~ text)
      for text <- lacks, do: refute(system =~ text)
    end

    # The default offers the memory tools only.
    default = Prompt.system(project, session)
    assert default == Prompt.system(project, session, :voice, tools: memory)
  end

  test "a delivery's prompt has only the delivery rule", %{project: project} do
    :ok = Projects.append_memory(project, "MEMORY-MARKER")
    {:ok, session} = Sessions.create_session(project.id)

    for tools <- [[], ~w(save_memory update_notes web_search search_details)] do
      system = Prompt.system(project, session, :voice, tools: tools, delivery: true)
      assert system =~ "You are iexcat, a voice assistant."
      assert system =~ @delivery
      assert system =~ "## Memory (MEMORY.md)\n- MEMORY-MARKER"

      for text <- ["save_memory", "update_notes", @memory_off, "web_search", @search_off],
          do: refute(system =~ text)
    end
  end

  test "the length rule is in every kind of prompt, short by default", %{project: project} do
    {:ok, session} = Sessions.create_session(project.id)

    for mode <- [:voice, :text], delivery <- [false, true] do
      opts = [delivery: delivery]
      default = Prompt.system(project, session, mode, opts)
      assert default == Prompt.system(project, session, mode, [length: "short"] ++ opts)

      for {length, rule} <- [
            {"short", "at most 30 words"},
            {"medium", "60 to 90 words"},
            {"long", "180 to 250 words"}
          ] do
        system = Prompt.system(project, session, mode, [length: length] ++ opts)
        assert [_, section] = String.split(system, "## Answer length\n")
        assert section =~ rule
        assert section =~ "When they ask for a detailed answer, give a long one"
      end
    end
  end
end
