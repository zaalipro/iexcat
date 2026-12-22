defmodule Iexcat.SearchesTest do
  use Iexcat.DataCase

  import Test.SessionHelpers, only: [flush_changes: 0, ready: 2]

  alias Iexcat.{Projects, Searches, Sessions}
  alias Iexcat.Searches.Runner

  @lost "It was cut off by a restart; ask again."

  setup do
    {:ok, project} = Projects.create_project("Research")
    {:ok, session} = Sessions.create_session(project.id)
    {:ok, other} = Sessions.create_session(project.id)
    Phoenix.PubSub.subscribe(Iexcat.PubSub, "session:#{session.id}")
    %{sid: session.id, other: other.id}
  end

  defp ids(rows), do: Enum.map(rows, & &1.id)

  test "start, finish and queue order", %{sid: sid} do
    a = Searches.start(sid, "best-selling car")
    assert %{status: "running", query: "best-selling car", finished_at: nil} = a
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

  test "pages are the digest's numbered lines" do
    digest =
      Runner.digest("About 2. This (https://not.example)", [
        %{title: "Cars (2026)", url: "https://www.cars.example/top?a=(1)", snippet: "The RAV4."},
        %{title: "", url: "http://b.example", snippet: nil},
        %{title: "Not a page", url: "javascript:alert(1)", snippet: "3. x"}
      ])

    assert Searches.pages(digest) == [
             %{
               title: "Cars (2026)",
               url: "https://www.cars.example/top?a=(1)",
               site: "cars.example"
             },
             %{title: "b.example", url: "http://b.example", site: "b.example"}
           ]

    # The last line was cut off at the digest's end.
    assert Searches.pages("1. Cars (https://cars.exa") == []
    assert Searches.pages("No results.") == []
    assert Searches.pages(nil) == []
  end

  test "the answer is the digest's first line" do
    results = [%{title: "Cars", url: "https://cars.example", snippet: "Answer: no"}]
    assert Searches.answer(Runner.digest("The RAV4.\nIt won.", results)) == "The RAV4. It won."
    assert Searches.answer(Runner.digest(nil, results)) == nil
    assert Searches.answer(nil) == nil
  end

  test "clean_query" do
    assert Searches.clean_query("  Best\n selling\tcar ") == "Best selling car"
    assert Searches.clean_query(String.duplicate("a", 450)) == String.duplicate("a", 400)

    for term <- [nil, %{}, ["a"], true], do: assert(Searches.clean_query(term) == "")

    assert Searches.clean_query(42) == "42"

    # Quotes and emoji stay; the cap counts characters, not bytes.
    assert Searches.clean_query(~s(the "best"\r\n\r\n car 🚗)) == ~s(the "best" car 🚗)
    assert String.length(Searches.clean_query(String.duplicate("🚗", 450))) == 400
    # Non-breaking spaces are whitespace too, and invalid UTF-8 doesn't raise.
    assert Searches.clean_query("Meilleure\u202Fvoiture\u00A0?") == "Meilleure voiture ?"
    assert Searches.clean_query(<<"car ", 255>>) == "car \uFFFD"
    assert Searches.clean_query(" \n\t ") == ""
  end
end
