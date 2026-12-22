defmodule IexcatWeb.SearchesListTest do
  @moduledoc """
  The session's web searches: the progress on the main screen
  (`#search-progress`) and the list in Activity (`#searches`). Rows are read from the database when a
  session opens, then on its `searches_changed` broadcasts. Tell me now and ×
  go over the voice channel (voice_channel_test.exs).
  """
  use IexcatWeb.ConnCase

  import Phoenix.LiveViewTest

  alias Iexcat.{Auth, Projects, Searches, Sessions}
  alias Iexcat.Searches.Runner

  @car "best-selling car"
  @train "fastest train"
  @tower "tallest tower"
  @bridge "longest bridge"

  setup %{conn: conn} do
    {:ok, project} = Projects.create_project("Searches")
    {:ok, session} = Sessions.create_session(project.id)
    conn = init_test_session(conn, auth_gen: Auth.generation())
    %{conn: conn, project: project, sid: session.id}
  end

  test "Activity lists each search with its state and actions", %{conn: conn, sid: sid} do
    lost = Searches.start(sid, @bridge)
    :ok = Searches.lose_running(sid)
    running = Searches.start(sid, @car)
    ready = ready(sid, @train)
    failed = failed(sid, @tower)

    {:ok, view, _html} = live(conn, ~p"/s/#{sid}")

    # Styled with list-style: none, a list needs its role for Safari to announce it.
    assert has_element?(view, "#p-transcript ul#searches[role=list][aria-label='Web searches']")

    for {search, state, waiting?} <- [
          {running, "Searching", false},
          {ready, "Ready", true},
          {failed, "Failed", true},
          {lost, "Failed", true}
        ] do
      item = "#search-#{search.id}[data-id='#{search.id}']"
      assert has_element?(view, "#{item} .search-query", search.query)
      assert has_element?(view, "#{item} .search-state", state)
      assert has_element?(view, "#{item} [data-cancel][aria-label='Remove: #{search.query}']")
      # A running search can only be removed; a waiting one can be told too.
      assert has_element?(view, "#{item} [data-read][title='Tell me now']") == waiting?
    end
  end

  test "bar and list follow searches_changed", %{conn: conn, sid: sid} do
    {:ok, view, _html} = live(conn, ~p"/s/#{sid}")
    refute has_element?(view, "#search-progress")
    refute has_element?(view, "#searches li")

    search = Searches.start(sid, @car)
    _ = :sys.get_state(view.pid)
    assert has_element?(view, "#progress-#{search.id}[data-status=running]")
    assert line(view) == "Searching: #{@car}"
    assert has_element?(view, "#search-#{search.id} .search-state", "Searching")

    Searches.finish(search, {:ok, %{provider: "tavily", digest: "d"}})
    _ = :sys.get_state(view.pid)
    assert has_element?(view, "#progress-#{search.id}[data-status=ready]")
    assert has_element?(view, "#search-#{search.id} .search-state", "Ready")
  end

  test "the line counts several searches and says how to hear them", %{conn: conn, sid: sid} do
    ready(sid, @train)
    {:ok, view, _html} = live(conn, ~p"/s/#{sid}")
    assert line(view) == "Ready: #{@train} · turn on voice to hear it"

    failed(sid, @tower)
    ready(sid, @bridge)
    _ = :sys.get_state(view.pid)
    assert line(view) == "2 ready, 1 failed · turn on voice to hear them"

    # While one still runs, the counts have the line to themselves.
    Searches.start(sid, @car)
    _ = :sys.get_state(view.pid)
    assert line(view) == "1 searching, 2 ready, 1 failed"
  end

  test "the hint goes once voice is on", %{conn: conn, sid: sid} do
    ready(sid, @train)
    {:ok, view, _html} = live(conn, ~p"/s/#{sid}")
    send(view.pid, {:state, :listening})
    assert line(view) == "Ready: #{@train}"
  end

  test "the search being told is marked until the reply ends", %{conn: conn, sid: sid} do
    told = ready(sid, @car)
    {:ok, view, _html} = live(conn, ~p"/s/#{sid}")

    for ended <- [:listening, :idle] do
      broadcast(sid, {:state, :thinking})
      broadcast(sid, {:telling, told.id})
      assert has_element?(view, "#progress-#{told.id}[data-status=telling]")
      assert line(view) == @car
      assert has_element?(view, "#search-#{told.id} .search-state", "Telling you")
      refute has_element?(view, "#search-#{told.id} [data-read]")

      broadcast(sid, {:state, :speaking})
      assert has_element?(view, "#progress-#{told.id}[data-status=telling]")

      broadcast(sid, {:state, ended})
      refute has_element?(view, "[data-status=telling]")
      assert has_element?(view, "#search-#{told.id} [data-read]")
    end

    ready(sid, @train)
    Searches.start(sid, @tower)
    broadcast(sid, {:telling, told.id})
    assert line(view) == "#{@car} · 1 ready, 1 searching"
  end

  test "the bar unfolds a row for each search", %{conn: conn, sid: sid} do
    pages =
      "1. One (https://www.a.example/1)\n\n2. Two (https://b.example/2)\n\n3. Three (https://a.example/3)"

    lost = Searches.start(sid, @bridge)
    :ok = Searches.lose_running(sid)
    running = Searches.start(sid, @car)

    ready =
      Searches.finish(Searches.start(sid, @train), {:ok, %{provider: "tavily", digest: pages}})

    answer = ready(sid, @tower)

    nothing =
      Searches.finish(
        Searches.start(sid, @tower),
        {:ok, %{provider: "brave", digest: Runner.digest(nil, [])}}
      )

    failed = failed(sid, @tower)

    {:ok, view, _html} = live(conn, ~p"/s/#{sid}")
    assert has_element?(view, "#search-bar[aria-expanded=false][aria-controls=search-list]")
    assert has_element?(view, "#search-bar[phx-click*=toggle_class]")

    for {search, status, detail} <- [
          {running, "running", "Searching the web"},
          {ready, "ready", "Found 3 pages: a.example, b.example"},
          {answer, "ready", "Found an answer"},
          {nothing, "ready", "Nothing found"},
          {failed, "failed", "Tavily: out of credits."},
          {lost, "failed", "It was cut off by a restart; ask again."}
        ] do
      row = "#search-list #progress-#{search.id}[data-id='#{search.id}'][data-status=#{status}]"
      assert has_element?(view, "#{row} .search-query", search.query)
      assert has_element?(view, "#{row} .search-detail", detail)
      assert has_element?(view, "#{row} [data-cancel]")
      assert has_element?(view, "#{row} [data-read]") == (status != "running")
    end

    # A row unfolds what was found, or why nothing was.
    assert has_element?(view, "#progress-#{ready.id} .search-open[phx-click*=toggle_class]")
    assert has_element?(view, "#more-#{ready.id} a[href='https://b.example/2']", "Two")
    assert has_element?(view, "#more-#{failed.id}", "Tavily: out of credits.")

    # While it is read out, that is what was said so far, the last sentence lit.
    broadcast(sid, {:telling, ready.id})
    broadcast(sid, {:caption, :assistant, "It is fast.", true})
    broadcast(sid, {:caption, :assistant, "Very fast.", true})
    assert has_element?(view, "#more-#{ready.id} .told", ~r/It is fast\.\s+Very fast\./)
    assert has_element?(view, "#more-#{ready.id} .told .now", "Very fast.")
    row = "#progress-#{ready.id}[data-status=telling]"
    assert has_element?(view, "#{row} .search-detail", "Reading it out now")
    refute has_element?(view, "#{row} [data-read]")
  end

  test "a search that runs already keeps its age", %{conn: conn, sid: sid} do
    search = Searches.start(sid, @car)
    started = DateTime.add(search.inserted_at, -100)
    search |> Ecto.Changeset.change(inserted_at: started) |> Iexcat.Repo.update!()

    {:ok, view, _html} = live(conn, ~p"/s/#{sid}")
    assert has_element?(view, "#progress-#{search.id}[data-age^='10']")
  end

  test "delivered and cancelled rows leave the list", %{conn: conn, sid: sid} do
    sid |> ready(@bridge) |> Searches.delivered()
    sid |> Searches.start(@tower) |> Searches.cancel()
    ready = ready(sid, @car)
    running = Searches.start(sid, @train)

    {:ok, view, _html} = live(conn, ~p"/s/#{sid}")

    assert view |> element("#searches") |> render() |> LazyHTML.from_fragment() |> ids() ==
             ["search-#{ready.id}", "search-#{running.id}"]

    Searches.delivered(ready)
    _ = :sys.get_state(view.pid)
    refute has_element?(view, "#search-#{ready.id}")
    assert has_element?(view, "#search-#{running.id}")

    Searches.cancel(running)
    _ = :sys.get_state(view.pid)
    refute has_element?(view, "#searches li")
    refute has_element?(view, "#search-progress")
  end

  test "another session shows its own searches", %{conn: conn, project: project, sid: sid} do
    first = Searches.start(sid, @car)
    {:ok, other} = Sessions.create_session(project.id)
    second = Searches.start(other.id, @train)

    {:ok, view, _html} = live(conn, ~p"/s/#{sid}")
    assert has_element?(view, "#search-#{first.id}")

    view |> element("#rail #session-#{other.id}") |> render_click()
    assert_patch(view, ~p"/s/#{other.id}")
    assert has_element?(view, "#search-#{second.id}")
    refute has_element?(view, "#search-#{first.id}")

    # A late broadcast from the session left behind changes nothing.
    send(view.pid, {:searches_changed, sid})
    refute has_element?(view, "#search-#{first.id}")
  end

  # The thread shows the last 20 chat messages: an event row (a search's
  # results) doesn't take one of their places.
  test "event rows don't push chat messages out of the thread", %{conn: conn, sid: sid} do
    [first, second | _] =
      for n <- 1..21 do
        role = if rem(n, 2) == 1, do: "user", else: "assistant"
        {:ok, message} = Sessions.add_message(sid, %{role: role, content: "Message #{n}."})
        message
      end

    {:ok, event} =
      Sessions.add_message(sid, %{
        role: "event",
        tool_name: "web_search",
        tool_args: %{"query" => @car, "search_id" => 1, "failed" => false},
        content: "About the best-selling car."
      })

    {:ok, view, _html} = live(conn, ~p"/s/#{sid}")
    send(view.pid, {:state, :chatting})

    assert has_element?(view, "#chat-thread #chat-message-#{second.id}")
    refute has_element?(view, "#chat-message-#{first.id}")
    refute has_element?(view, "#chat-message-#{event.id}")
  end

  defp ready(sid, query) do
    sid
    |> Searches.start(query)
    |> Searches.finish({:ok, %{provider: "tavily", digest: "About #{query}."}})
  end

  defp failed(sid, query),
    do: sid |> Searches.start(query) |> Searches.finish({:error, "Tavily: out of credits."})

  defp broadcast(sid, message),
    do: Phoenix.PubSub.broadcast(Iexcat.PubSub, "session:#{sid}", message)

  defp line(view) do
    view
    |> element("#search-line")
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.text()
    |> String.split()
    |> Enum.join(" ")
  end

  defp ids(document) do
    document |> LazyHTML.query("li") |> LazyHTML.attribute("id")
  end
end
