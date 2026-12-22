defmodule Iexcat.SearchesTest do
  use Iexcat.DataCase

  alias Iexcat.{Projects, Searches, Sessions}

  @lost "It was cut off by a restart; ask again."

  setup do
    {:ok, project} = Projects.create_project("Research")
    {:ok, session} = Sessions.create_session(project.id)
    {:ok, other} = Sessions.create_session(project.id)
    Phoenix.PubSub.subscribe(Iexcat.PubSub, "session:#{session.id}")
    %{sid: session.id, other: other.id}
  end

  defp ids(rows), do: Enum.map(rows, & &1.id)

  defp ready(sid, query) do
    sid
    |> Searches.start(query)
    |> Searches.finish({:ok, %{provider: "tavily", digest: "About #{query}."}})
  end

  defp add_event(sid, search_id, query) do
    {:ok, event} =
      Sessions.add_message(sid, %{
        role: "event",
        tool_name: "web_search",
        tool_args: %{"query" => query, "search_id" => search_id, "failed" => false},
        content: "About #{query}."
      })

    event
  end

  # Two event rows that name no search: one without a search_id, one with a null one.
  defp add_events_without_search(sid) do
    for args <- [%{"query" => "no id"}, %{"query" => "null id", "search_id" => nil}] do
      {:ok, _event} =
        Sessions.add_message(sid, %{
          role: "event",
          tool_name: "web_search",
          tool_args: args,
          content: "About nothing."
        })
    end
  end

  defp flush_changes do
    receive do
      {:searches_changed, _} -> flush_changes()
    after
      0 -> :ok
    end
  end

  test "start, finish and queue order", %{sid: sid} do
    a = Searches.start(sid, "best-selling car")
    assert %{status: "running", query: "best-selling car", brain_errors: 0, finished_at: nil} = a
    assert_receive {:searches_changed, ^sid}

    b = Searches.start(sid, "tallest tower")
    _still_running = Searches.start(sid, "fastest train")
    flush_changes()

    b = Searches.finish(b, {:ok, %{provider: "brave", digest: "The Burj Khalifa."}})
    assert %{status: "ready", provider: "brave", digest: "The Burj Khalifa.", error: nil} = b
    assert %DateTime{} = b.finished_at
    assert_receive {:searches_changed, ^sid}

    a = Searches.finish(a, {:error, "Tavily: out of credits."})
    assert %{status: "failed", error: "Tavily: out of credits.", digest: nil} = a
    assert %DateTime{} = a.finished_at

    # Finish order, not start order; the running search isn't waiting yet.
    assert [%{status: "ready"}, %{status: "failed", error: "Tavily: out of credits."}] =
             queue = Searches.queue(sid)

    assert ids(queue) == [b.id, a.id]
  end

  test "visible leaves out cancelled and delivered rows", %{sid: sid} do
    lost = Searches.start(sid, "cut off")
    :ok = Searches.lose_running(sid)
    running = Searches.start(sid, "still going")
    ready = ready(sid, "waiting")
    failed = sid |> Searches.start("broken") |> Searches.finish({:error, "Brave: bad key."})
    flush_changes()

    assert %{status: "cancelled"} = sid |> Searches.start("dropped") |> Searches.cancel()
    assert_receive {:searches_changed, ^sid}
    assert %{status: "delivered"} = heard = sid |> ready("heard") |> Searches.delivered()
    assert %DateTime{} = heard.delivered_at
    assert_receive {:searches_changed, ^sid}

    assert ids(Searches.visible(sid)) == [lost.id, running.id, ready.id, failed.id]
    assert ids(Searches.queue(sid)) == [lost.id, ready.id, failed.id]
  end

  test "a second brain error fails the search", %{sid: sid} do
    search = ready(sid, "best-selling car")
    flush_changes()

    once = Searches.brain_error(search)
    assert %{brain_errors: 1, status: "ready", error: nil} = once
    assert_receive {:searches_changed, ^sid}

    twice = Searches.brain_error(once)

    assert %{brain_errors: 2, status: "failed", error: "Its results couldn't be read out."} =
             twice

    assert %{brain_errors: 2, status: "failed"} = Searches.get(sid, search.id)
    # It stays queued, now as a failure notice.
    assert ids(Searches.queue(sid)) == [search.id]
  end

  # Their own text says what to do next (top up, fix the key, ask again).
  test "brain errors keep a failed or lost search's own failure text", %{sid: sid} do
    failed = sid |> Searches.start("broken") |> Searches.finish({:error, "Brave: bad key."})
    lost = Searches.start(sid, "cut off")
    :ok = Searches.lose_running(sid)
    lost = Searches.get(sid, lost.id)

    for {search, status, error} <- [{failed, "failed", "Brave: bad key."}, {lost, "lost", @lost}] do
      twice = search |> Searches.brain_error() |> Searches.brain_error()
      assert %{brain_errors: 2, status: ^status, error: ^error} = twice
      assert %{brain_errors: 2, status: ^status, error: ^error} = Searches.get(sid, search.id)
    end
  end

  test "get is scoped to the session", %{sid: sid, other: other} do
    mine = Searches.start(sid, "mine")
    theirs = Searches.start(other, "theirs")

    assert Searches.get(sid, mine.id).id == mine.id
    assert Searches.get(other, theirs.id).id == theirs.id
    assert Searches.get(sid, theirs.id) == nil
    assert Searches.get(sid, theirs.id + 1_000) == nil
  end

  test "lose_running only touches this session", %{sid: sid, other: other} do
    cut_off = Searches.start(sid, "cut off")
    waiting = ready(sid, "waiting")
    elsewhere = Searches.start(other, "elsewhere")
    flush_changes()

    assert Searches.lose_running(sid) == :ok
    assert_receive {:searches_changed, ^sid}

    assert %{status: "lost", error: @lost, finished_at: %DateTime{}} =
             Searches.get(sid, cut_off.id)

    assert %{status: "ready", error: nil} = Searches.get(sid, waiting.id)
    assert %{status: "running"} = Searches.get(other, elsewhere.id)
    assert ids(Searches.queue(sid)) == [waiting.id, cut_off.id]

    # Nothing left to lose: nothing is written, nobody is told.
    assert Searches.lose_running(sid) == :ok
    refute_received {:searches_changed, _}
  end

  test "mark_lost_on_boot marks every running search lost", %{sid: sid, other: other} do
    mine = Searches.start(sid, "mine")
    theirs = Searches.start(other, "theirs")
    done = ready(sid, "done")
    flush_changes()

    assert Searches.mark_lost_on_boot() == :ignore

    for {session_id, search} <- [{sid, mine}, {other, theirs}] do
      assert %{status: "lost", error: @lost, finished_at: %DateTime{}} =
               Searches.get(session_id, search.id)
    end

    assert %{status: "ready", error: nil} = Searches.get(sid, done.id)
    # It runs at boot, before anyone could listen.
    refute_received {:searches_changed, _}
  end

  test "delete_undelivered_events keeps events of delivered searches",
       %{sid: sid, other: other} do
    heard = sid |> ready("heard") |> Searches.delivered()
    # Left by a crash during its delivery: the answer was never heard.
    unheard = ready(sid, "unheard")
    dropped = sid |> ready("dropped") |> Searches.cancel()
    {:ok, user} = Sessions.add_message(sid, %{role: "user", content: "what did you find?"})
    kept = add_event(sid, heard.id, heard.query)
    _ = add_event(sid, unheard.id, unheard.query)
    _ = add_event(sid, dropped.id, dropped.query)
    _gone = add_event(sid, dropped.id + 1_000, "no longer exists")
    elsewhere = add_event(other, ready(other, "elsewhere").id, "elsewhere")

    assert Searches.delete_undelivered_events(sid) == :ok
    assert ids(Sessions.transcript(sid)) == [user.id, kept.id]
    assert ids(Sessions.transcript(other)) == [elsewhere.id]
    # The search stays queued, so its answer is delivered again.
    assert ids(Searches.queue(sid)) == [unheard.id]
  end

  test "delete_undelivered_events deletes event rows that name no search", %{sid: sid} do
    # While no search of the session is delivered.
    add_events_without_search(sid)
    assert Searches.delete_undelivered_events(sid) == :ok
    assert Sessions.transcript(sid) == []

    # Once one is.
    heard = sid |> ready("heard") |> Searches.delivered()
    kept = add_event(sid, heard.id, heard.query)
    add_events_without_search(sid)
    assert Searches.delete_undelivered_events(sid) == :ok
    assert ids(Sessions.transcript(sid)) == [kept.id]
  end

  test "clean_query and normalize" do
    assert Searches.clean_query("  Best\n selling\tcar ") == "Best selling car"
    assert Searches.clean_query(String.duplicate("a", 450)) == String.duplicate("a", 400)
    assert Searches.normalize("  Best\n selling\tcar ") == "best selling car"
    # The model sees a query's double quotes as single ones; both are one key.
    assert Searches.normalize(~s(Best "Selling" car)) == "best 'selling' car"
    assert Searches.clean_query(~s(Best "Selling" car)) == ~s(Best "Selling" car)

    for term <- [nil, %{}, ["a"], true], do: assert(Searches.clean_query(term) == "")

    assert Searches.clean_query(42) == "42"
    assert Searches.normalize(nil) == ""

    # Quotes and emoji stay; the cap counts characters, not bytes.
    assert Searches.clean_query(~s(the "best"\r\n\r\n car 🚗)) == ~s(the "best" car 🚗)
    assert String.length(Searches.clean_query(String.duplicate("🚗", 450))) == 400
    # Non-breaking spaces are whitespace too, and invalid UTF-8 doesn't raise.
    assert Searches.normalize("Meilleure\u202Fvoiture\u00A0?") == "meilleure voiture ?"
    assert Searches.clean_query(<<"car ", 255>>) == "car \uFFFD"
    assert Searches.clean_query(" \n\t ") == ""
  end
end
