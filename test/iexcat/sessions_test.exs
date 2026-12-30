defmodule Iexcat.SessionsTest do
  use Iexcat.DataCase

  alias Iexcat.{Projects, Searches, Sessions, Settings}
  alias Iexcat.Voice.SessionServer

  setup do
    {:ok, project} = Projects.create_project("Skincare")
    %{project: project}
  end

  defp ids(sessions), do: Enum.map(sessions, & &1.id)

  defp create_sessions(project, n) do
    for _ <- 1..n do
      {:ok, session} = Sessions.create_session(project.id)
      session
    end
  end

  test "renaming keeps the session's place and tells every rail", %{project: project} do
    [older, newer] = create_sessions(project, 2)
    Phoenix.PubSub.subscribe(Iexcat.PubSub, "workspace")

    assert {:ok, %{title: "Hook ideas"}} = Sessions.rename_session(older, "  Hook ideas ")
    assert_receive {:workspace_changed}
    assert Sessions.get_session!(older.id).title == "Hook ideas"
    assert Sessions.get_session!(older.id).updated_at == older.updated_at
    assert ids(Sessions.list_sessions(project.id)) == [newer.id, older.id]

    assert {:error, %Ecto.Changeset{}} =
             Sessions.rename_session(older, String.duplicate("x", 201))

    assert Sessions.get_session!(older.id).title == "Hook ideas"
  end

  test "pinned sessions come first, the latest pin on top; unpinning restores the order",
       %{project: project} do
    [a, b, c] = create_sessions(project, 3)
    assert ids(Sessions.list_sessions(project.id)) == [c.id, b.id, a.id]
    Phoenix.PubSub.subscribe(Iexcat.PubSub, "workspace")

    assert {:ok, %{pinned_at: %DateTime{}}} = Sessions.pin_session(a, true)
    assert_receive {:workspace_changed}
    {:ok, _} = Sessions.pin_session(b, true)
    assert ids(Sessions.list_sessions(project.id)) == [b.id, a.id, c.id]

    assert {:ok, %{pinned_at: nil}} = Sessions.pin_session(b, false)
    assert ids(Sessions.list_sessions(project.id)) == [a.id, c.id, b.id]
    # Pins are not activity: the root still opens the most recently used session.
    assert Sessions.get_session!(a.id).updated_at == a.updated_at
    assert Sessions.latest_session().id == c.id
  end

  test "a project opens on its first session, or a new one when it has none",
       %{project: project} do
    assert {:ok, created} = Sessions.first_or_create_session(project.id)
    assert created.title == "New session"
    assert {:ok, %{id: id}} = Sessions.first_or_create_session(project.id)
    assert id == created.id

    [newer] = create_sessions(project, 1)
    assert {:ok, %{id: id}} = Sessions.first_or_create_session(project.id)
    assert id == newer.id

    {:ok, _} = Sessions.pin_session(created, true)
    assert {:ok, %{id: id}} = Sessions.first_or_create_session(project.id)
    assert id == created.id
    assert length(Sessions.list_sessions(project.id)) == 2
  end

  test "deleting a session stops its live process, then deletes it, its messages and searches",
       %{project: project} do
    [session, kept] = create_sessions(project, 2)
    {:ok, _} = Sessions.add_message(session.id, %{role: "user", content: "delete me"})
    {:ok, kept_message} = Sessions.add_message(kept.id, %{role: "user", content: "keep me"})
    _ = Searches.start(session.id, "best-selling car")
    pid = start_supervised!({SessionServer, session.id})
    ref = Process.monitor(pid)
    Phoenix.PubSub.subscribe(Iexcat.PubSub, "workspace")

    assert :ok = Sessions.delete_session(session)
    assert_receive {:DOWN, ^ref, :process, ^pid, :shutdown}
    assert_receive {:workspace_changed}
    assert Sessions.get_session(session.id) == nil
    # The messages and searches go with it (ON DELETE CASCADE, foreign keys are on).
    assert Repo.aggregate(where(Iexcat.Sessions.Message, session_id: ^session.id), :count) == 0
    assert Repo.aggregate(Iexcat.Searches.Search, :count) == 0
    assert ids(Sessions.transcript(kept.id)) == [kept_message.id]
    # A client of the deleted session can't start it again.
    assert SessionServer.ensure_started(session.id) == {:error, :not_found}
    # Deleting it again (another tab was quicker) is fine.
    assert :ok = Sessions.delete_session(session)
  end

  test "a first message without spaces gives a title of 80 characters", %{project: project} do
    {:ok, session} = Sessions.create_session(project.id)
    address = "https://example.com/" <> String.duplicate("a", 300)
    {:ok, _} = Sessions.add_message(session.id, %{role: "user", content: address})
    assert Sessions.get_session!(session.id).title == String.slice(address, 0, 80)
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

  test "event rows and web answers are saved, and a message can be deleted",
       %{project: project} do
    {:ok, session} = Sessions.create_session(project.id)

    {:ok, event} =
      Sessions.add_message(session.id, %{
        role: "event",
        tool_name: "web_search",
        tool_args: %{"query" => "best-selling car", "search_id" => 7, "failed" => false},
        content: "The Toyota RAV4."
      })

    {:ok, answer} =
      Sessions.add_message(session.id, %{role: "assistant", content: "A RAV4.", web: true})

    assert [
             %{role: "event", web: false, tool_args: %{"search_id" => 7, "failed" => false}},
             %{role: "assistant", web: true}
           ] = Sessions.transcript(session.id)

    # An event row is no user turn: the session keeps its title.
    assert Sessions.get_session!(session.id).title == "New session"

    assert {:error, changeset} = Sessions.add_message(session.id, %{role: "system"})
    assert %{role: ["is invalid"]} = errors_on(changeset)

    assert Sessions.delete_message(event) == :ok
    assert ids(Sessions.transcript(session.id)) == [answer.id]
    # Deleting it again (it went with a cleanup) is fine.
    assert Sessions.delete_message(event) == :ok
  end

  test "compact marks exactly the summarised messages and stores the summary",
       %{project: project} do
    {:ok, session} = Sessions.create_session(project.id)

    for i <- 1..25 do
      role = if rem(i, 2) == 1, do: "user", else: "assistant"
      {:ok, _} = Sessions.add_message(session.id, %{role: role, content: "message #{i}"})
    end

    # The Compactor picks what to summarise, then calls the Brain; a row
    # saved during that call (say, the assistant's reply) must stay active
    # and must not push an unsummarised message into the compacted set.
    summarised = session.id |> Sessions.active_messages() |> Enum.take(5)
    {:ok, _} = Sessions.add_message(session.id, %{role: "assistant", content: "message 26"})

    assert :ok =
             Sessions.compact(session.id, Enum.map(summarised, & &1.id), "We talked about hooks.")

    active = Sessions.active_messages(session.id)
    all = Sessions.transcript(session.id)

    assert length(active) == 21
    assert Enum.count(all, & &1.compacted) == 5
    assert hd(active).content == "message 6"
    assert List.last(active).content == "message 26"
    assert Sessions.get_session!(session.id).summary == "We talked about hooks."
  end

  describe "a conversation's choices" do
    setup %{project: project} do
      {:ok, session} = Sessions.create_session(project.id)
      {:ok, other} = Settings.add_brain()
      %{session: session, sid: session.id, other: other}
    end

    defp choices(sid), do: Sessions.get_session!(sid).choices

    test "each field is saved, every page is told and the order stays",
         %{session: session, sid: sid, other: other} do
      assert choices(sid) == %{}
      Phoenix.PubSub.subscribe(Iexcat.PubSub, "workspace")

      assert Sessions.choose(sid, "model", "own") == :ok
      assert_receive {:workspace_changed}
      assert Sessions.choose(sid, "effort", "xhigh") == :ok
      own = %{"id" => "brain", "model" => "own", "effort" => "xhigh"}
      assert choices(sid) == %{"brain" => own}

      assert Sessions.choose(sid, "effort", "") == :ok
      assert choices(sid) == %{"brain" => %{own | "effort" => nil}}

      # Another provider brings its own model and effort.
      assert Sessions.choose(sid, "provider", other) == :ok
      assert choices(sid) == %{"brain" => %{"id" => other}}
      assert Sessions.choose(sid, "effort", "low") == :ok
      assert choices(sid) == %{"brain" => %{"id" => other, "effort" => "low"}}

      sarah = %{"voice_id" => "v1", "voice_name" => "Sarah"}
      assert Sessions.choose(sid, "length", "long") == :ok
      assert Sessions.choose(sid, "voice", sarah) == :ok
      assert %{"answers" => %{"length" => "long"}, "mouth" => ^sarah} = choices(sid)
      assert Sessions.choose(sid, "voice", %{"groq_voice" => "troy"}) == :ok
      assert choices(sid)["mouth"] == %{"groq_voice" => "troy"}
      assert Sessions.get_session!(sid).updated_at == session.updated_at

      assert Sessions.clear_choices(sid) == :ok
      assert choices(sid) == %{}
    end

    test "notes the Brain that refused tools, beside the choices", %{sid: sid} do
      :ok = Sessions.choose(sid, "length", "long")
      brain = %{"id" => "brain", "model" => "own", "effort" => "low"}
      assert Sessions.refuse_tools(sid, Map.put(brain, "other", 1)) == :ok
      assert choices(sid) == %{"answers" => %{"length" => "long"}, "no_tools" => brain}
    end

    test "a choice of a removed provider isn't added to", %{sid: sid, other: other} do
      :ok = Sessions.choose(sid, "provider", other)
      :ok = Sessions.choose(sid, "model", "own")
      :ok = Settings.delete_brain(other)
      :ok = Sessions.choose(sid, "effort", "low")
      assert choices(sid) == %{"brain" => %{"id" => "brain", "effort" => "low"}}
    end

    test "anything else is refused", %{sid: sid} do
      Phoenix.PubSub.subscribe(Iexcat.PubSub, "workspace")

      for {field, value} <- [
            {"provider", "brain_gone"},
            {"model", "  "},
            {"model", nil},
            {"effort", "huge"},
            {"length", "endless"},
            {"voice", "v1"},
            {"voice", %{"voice_id" => "v1"}},
            {"title", "x"}
          ],
          do: assert(Sessions.choose(sid, field, value) == {:error, :invalid})

      assert choices(sid) == %{}
      refute_received {:workspace_changed}
    end
  end
end
