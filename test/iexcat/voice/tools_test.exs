defmodule Iexcat.Voice.ToolsTest do
  use Iexcat.DataCase

  alias Iexcat.{Projects, Sessions}
  alias Iexcat.Voice.{Prompt, Tools}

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

    system = Prompt.system(project, session)

    positions =
      for part <- [
            "save_memory",
            "## Project notes (AGENTS.md)\n",
            "NOTES-MARKER",
            "## Memory (MEMORY.md)\n",
            "MEMORY-MARKER",
            "## Earlier in this conversation\n",
            "SUMMARY-MARKER"
          ] do
        assert {pos, _} = :binary.match(system, part)
        pos
      end

    assert positions == Enum.sort(positions)

    {:ok, fresh} = Sessions.create_session(project.id)

    assert :binary.match(Prompt.system(project, fresh), "## Earlier in this conversation") ==
             :nomatch
  end

  # "Save 12345" came through speech recognition mixed with other words, and
  # the model asked again instead of saving anything.
  test "prompt asks for the save in the same reply, even from a partly misheard request",
       %{project: project} do
    {:ok, session} = Sessions.create_session(project.id)
    voice = Prompt.system(project, session)

    for rule <- [
          "call save_memory in that same reply",
          "leave out words that look misheard",
          "If you just asked what to save, their next answer is the thing to save.",
          "tell them in one short sentence exactly what you saved",
          "come from speech recognition"
        ] do
      assert voice =~ rule
    end

    text = Prompt.system(project, session, :text)
    assert text =~ "call save_memory in that same reply"
    refute text =~ "speech recognition"
  end

  # Whisper turns noise into "Thank you." and the like, and a junk line in
  # MEMORY.md would be in every later prompt. Saved lines can't be removed by
  # voice, so a correction is a new line plus an edit in the Memory tab.
  test "prompt saves nothing when nothing clear is left and says how to correct a line",
       %{project: project} do
    {:ok, session} = Sessions.create_session(project.id)
    system = Prompt.system(project, session)

    for rule <- [
          "Don't save anything when no clear fact is left to keep",
          ~s(when the answer is only "thank you"),
          "or when they change their mind",
          "If nothing clear is left, ask once what to save.",
          "you can't change or remove lines",
          "can be edited or deleted in the Memory tab"
        ] do
      assert system =~ rule
    end

    refute system =~ "so they can correct it"
  end

  test "without tools the prompt says saving is off instead of asking for tool calls",
       %{project: project} do
    {:ok, session} = Sessions.create_session(project.id)

    for mode <- [:voice, :text] do
      system = Prompt.system(project, session, mode, false)
      refute system =~ "save_memory"
      refute system =~ "update_notes"
      assert system =~ "turned off"
      assert system =~ "## Memory (MEMORY.md)"
    end
  end
end
