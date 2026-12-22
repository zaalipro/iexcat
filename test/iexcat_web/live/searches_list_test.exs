defmodule IexcatWeb.SearchesListTest do
  @moduledoc """
  The main screen's list of web searches (`#searches`): rows read from the
  database when a session opens, then its `searches_changed` broadcasts.
  Clicks and × go over the voice channel (voice_channel_test.exs).
  """
  use IexcatWeb.ConnCase

  import Phoenix.LiveViewTest

  alias Iexcat.{Auth, Projects, Searches, Sessions}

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

  test "the list shows running, ready, failed and lost rows", %{conn: conn, sid: sid} do
    lost = Searches.start(sid, @bridge)
    :ok = Searches.lose_running(sid)
    running = Searches.start(sid, @car)
    ready = ready(sid, @train)
    failed = sid |> Searches.start(@tower) |> Searches.finish({:error, "Tavily: out of credits."})

    {:ok, view, _html} = live(conn, ~p"/s/#{sid}")

    assert has_element?(view, "#searches #search-#{running.id}.search.is-running")
    assert has_element?(view, "#search-#{running.id}", "Searching: #{@car}…")
    assert has_element?(view, "#search-#{ready.id}.is-ready", "Ready: #{@train}")
    assert has_element?(view, "#search-#{failed.id}.is-failed", "Failed: #{@tower}")
    assert has_element?(view, "#search-#{lost.id}.is-lost", "Cut off by a restart: #{@bridge}")
    # Only a ready one waits for voice.
    assert has_element?(view, "#search-#{ready.id} .search-hint", "turn on voice to hear it")
    refute has_element?(view, "#search-#{failed.id} .search-hint")

    # Styled with list-style: none, a list needs its role for Safari to announce it.
    assert has_element?(view, "ul#searches[role=list][aria-label='Web searches']")

    # A running search can only be removed; a waiting one can be read out too.
    refute has_element?(view, "#search-#{running.id} [data-read]")
    refute has_element?(view, "#search-#{running.id}-read")

    for %{id: id} <- [ready, failed, lost] do
      assert has_element?(view, "button#search-#{id}-read.search-read[data-read][type=button]")
      # The button's name says what it does, not only which search it is.
      assert has_element?(view, "#search-#{id}-read .sr-only", "Read now:")
    end

    # Each × says which search it removes.
    for {%{id: id}, query} <- [
          {running, @car},
          {ready, @train},
          {failed, @tower},
          {lost, @bridge}
        ] do
      assert has_element?(view, "#search-#{id}[data-id='#{id}']")

      assert has_element?(
               view,
               "button#search-#{id}-remove.search-x[data-cancel][type=button]" <>
                 "[aria-label='Remove: #{query}']"
             )
    end
  end

  test "it follows searches_changed", %{conn: conn, sid: sid} do
    {:ok, view, _html} = live(conn, ~p"/s/#{sid}")
    refute has_element?(view, "#searches li")

    search = Searches.start(sid, @car)
    _ = :sys.get_state(view.pid)
    assert has_element?(view, "#search-#{search.id}.is-running", "Searching: #{@car}…")

    Searches.finish(search, {:ok, %{provider: "tavily", digest: "d"}})
    _ = :sys.get_state(view.pid)
    assert has_element?(view, "#search-#{search.id}.is-ready", "Ready: #{@car}")
    refute has_element?(view, "#search-#{search.id}.is-running")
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
  end

  test "the hint shows only while voice is off", %{conn: conn, sid: sid} do
    %{id: id} = ready(sid, @car)
    {:ok, view, _html} = live(conn, ~p"/s/#{sid}")
    assert has_element?(view, "#searches.voice-off #search-#{id} .search-hint")
    # Only the query is line-clamped, so a long one can't cut the hint off.
    assert has_element?(view, "#search-#{id} .search-text", "Ready: #{@car}")
    refute has_element?(view, "#search-#{id} .search-text .search-hint")

    send(view.pid, {:state, :listening})
    refute has_element?(view, "#searches.voice-off")
    assert has_element?(view, "#searches #search-#{id}")

    send(view.pid, {:state, :idle})
    assert has_element?(view, "#searches.voice-off")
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

  defp ids(document) do
    document |> LazyHTML.query("li") |> LazyHTML.attribute("id")
  end
end
