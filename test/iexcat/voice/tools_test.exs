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
    :ok = Sessions.compact(session.id, 20, "SUMMARY-MARKER")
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
end
