defmodule Iexcat.SessionsTest do
  use Iexcat.DataCase

  alias Iexcat.{Projects, Sessions}

  setup do
    {:ok, project} = Projects.create_project("Skincare")
    %{project: project}
  end

  test "first user message titles the session", %{project: project} do
    {:ok, session} = Sessions.create_session(project.id)
    assert session.title == "New session"

    {:ok, _} =
      Sessions.add_message(session.id, %{
        role: "user",
        content: "what hooks worked best for skincare videos last week"
      })

    assert Sessions.get_session!(session.id).title == "what hooks worked best for skincare"

    {:ok, _} = Sessions.add_message(session.id, %{role: "user", content: "and what about food"})
    assert Sessions.get_session!(session.id).title == "what hooks worked best for skincare"
    assert Sessions.latest_session().id == session.id
  end

  test "compact keeps the last N and stores the summary", %{project: project} do
    {:ok, session} = Sessions.create_session(project.id)

    for i <- 1..25 do
      role = if rem(i, 2) == 1, do: "user", else: "assistant"
      {:ok, _} = Sessions.add_message(session.id, %{role: role, content: "message #{i}"})
    end

    assert :ok = Sessions.compact(session.id, 20, "We talked about hooks.")

    active = Sessions.active_messages(session.id)
    all = Sessions.transcript(session.id)

    assert length(active) == 20
    assert Enum.count(all, & &1.compacted) == 5
    assert hd(active).content == "message 6"
    assert List.last(active).content == "message 25"
    assert Sessions.get_session!(session.id).summary == "We talked about hooks."
  end
end
