defmodule IexcatWeb.ActivityLiveTest do
  @moduledoc """
  The Activity tab: its filters, its lines and the reader. The searches on top
  of it are in searches_list_test.exs, the lines' content in activity_test.exs.
  """
  use IexcatWeb.ConnCase

  import Ecto.Query
  import Phoenix.LiveViewTest

  alias Iexcat.{Auth, Projects, Repo, Searches, Sessions}
  alias Iexcat.Sessions.Message

  setup %{conn: conn} do
    {:ok, project} = Projects.create_project("Activity")
    {:ok, session} = Sessions.create_session(project.id)
    conn = init_test_session(conn, auth_gen: Auth.generation())
    %{conn: conn, sid: session.id, project: project}
  end

  test "an empty conversation says so", %{conn: conn, sid: sid} do
    {:ok, view, _html} = live(conn, ~p"/s/#{sid}")
    assert has_element?(view, "#p-transcript .act-empty", "Nothing said yet.")
    refute has_element?(view, "#reader")
    refute has_element?(view, "#filter-all")
  end

  test "the reader follows the newest line until another is chosen", %{conn: conn, sid: sid} do
    question = say(sid, "user", "Why is the sky blue?")
    answer = say(sid, "assistant", "Because of the air.")
    {:ok, view, _html} = live(conn, ~p"/s/#{sid}")
    assert reading(view) == {answer.id, "Because of the air."}
    assert has_element?(view, "#reader [data-copy]")
    assert has_element?(view, "#reader [data-step='1'][aria-disabled=true]")

    later = say(sid, "user", "And at night?")
    send(view.pid, {:state, :listening})
    assert reading(view) == {later.id, "And at night?"}
    refute has_element?(view, "#reader [data-copy]")

    view |> element("#msg-#{question.id}") |> render_click()
    assert reading(view) == {question.id, "Why is the sky blue?"}
    assert has_element?(view, "#reader [data-step='-1'][aria-disabled=true]")
    assert has_element?(view, "#reader [data-step='1'][aria-disabled=false]")
    assert has_element?(view, "#transcript[aria-activedescendant='msg-#{question.id}']")

    newest = say(sid, "assistant", "Then there is no light.")
    send(view.pid, {:state, :listening})
    assert reading(view) == {question.id, "Why is the sky blue?"}

    # Choosing the newest line follows the conversation again.
    view |> element("#msg-#{newest.id}") |> render_click()
    last = say(sid, "user", "Thanks.")
    send(view.pid, {:state, :listening})
    assert reading(view) == {last.id, "Thanks."}
  end

  test "an answer can be read while it is spoken", %{conn: conn, sid: sid} do
    say(sid, "assistant", "One.")
    say(sid, "user", "Tell me more.")
    {:ok, view, _html} = live(conn, ~p"/s/#{sid}")

    send(view.pid, {:state, :thinking})
    send(view.pid, {:caption, :assistant, "One.", true})
    send(view.pid, {:caption, :assistant, "Two.", true})
    assert has_element?(view, "#msg-live[aria-selected=true]", "One. Two.")
    assert has_element?(view, "#reader .reader-title", "Answering now")
    assert has_element?(view, "#reader .reader-text", "One. Two.")

    # Its row has what was heard so far. The same words said before stay.
    heard = say(sid, "assistant", "One.")
    send(view.pid, {:state, :speaking})
    refute has_element?(view, "#msg-#{heard.id}")
    assert view |> element("#transcript") |> render() =~ ~r/One\..*Tell me more\..*One\. Two\./s

    {:ok, _} = Sessions.update_message(heard, %{content: "One. Two."})
    send(view.pid, {:state, :listening})
    refute has_element?(view, "#msg-live")
    assert reading(view) == {heard.id, "One. Two."}
  end

  test "a typed answer can be read while it is written", %{conn: conn, sid: sid} do
    say(sid, "user", "Hi.")
    {:ok, view, _html} = live(conn, ~p"/s/#{sid}")
    send(view.pid, {:state, :chatting})
    send(view.pid, {:text_delta, sid, "Hello "})
    send(view.pid, {:text_delta, sid, "there."})
    assert has_element?(view, "#reader .reader-text", "Hello there.")
  end

  test "the reader says a saved answer again", %{conn: conn, sid: sid} do
    answer = say(sid, "assistant", "Because of the air.")
    question = say(sid, "user", "And at night?")
    {:ok, view, _html} = live(conn, ~p"/s/#{sid}")
    refute has_element?(view, "#reader-replay")

    view |> element("#msg-#{answer.id}") |> render_click()
    assert has_element?(view, "#reader-replay[data-replay='#{answer.id}'][aria-pressed=false]")

    # While it is said its line stays the only one.
    send(view.pid, {:state, :thinking})
    send(view.pid, {:replaying, answer.id})
    send(view.pid, {:caption, :assistant, "Because of the air.", true})
    assert has_element?(view, "#reader-replay[aria-pressed=true]")
    assert has_element?(view, "#caption", "Because of the air.")
    refute has_element?(view, "#msg-live")

    send(view.pid, {:state, :idle})
    assert has_element?(view, "#reader-replay[aria-pressed=false]")
    assert has_element?(view, "#msg-#{question.id}")
  end

  test "an answer still being spoken can't be said again yet", %{conn: conn, sid: sid} do
    {:ok, view, _html} = live(conn, ~p"/s/#{sid}")
    send(view.pid, {:caption, :assistant, "One.", true})
    assert has_element?(view, "#reader .reader-title", "Answering now")
    refute has_element?(view, "#reader-replay")
  end

  test "the panels, the reader and its text can be resized", %{conn: conn, sid: sid} do
    say(sid, "user", "Why is the sky blue?")
    {:ok, view, _html} = live(conn, ~p"/s/#{sid}")

    for panel <- ~w(rail side reader) do
      assert has_element?(view, "[data-resize=#{panel}][role=separator][tabindex='0']")
      assert has_element?(view, "##{panel}")
    end

    assert has_element?(view, "#reader [data-reader-text='-1']")
    assert has_element?(view, "#reader [data-reader-text='1']")
  end

  test "filters show one kind of line, and the reader its newest", %{conn: conn, sid: sid} do
    said = say(sid, "user", "Remember green.")

    saved =
      add(sid, %{
        role: "tool",
        tool_name: "save_memory",
        tool_args: %{"text" => "Likes green."},
        content: "Saved to memory."
      })

    {:ok, view, _html} = live(conn, ~p"/s/#{sid}")

    view |> element("#filter-talk") |> render_click()
    assert has_element?(view, "#filter-talk[aria-pressed=true]")
    refute has_element?(view, "#msg-#{saved.id}")
    assert reading(view) == {said.id, "Remember green."}

    view |> element("#filter-saved") |> render_click()
    refute has_element?(view, "#msg-#{said.id}")
    assert reading(view) == {saved.id, "Likes green."}

    view |> element("#filter-searches") |> render_click()
    assert has_element?(view, "#p-transcript .act-empty", "No finished searches yet.")
    refute has_element?(view, "#reader")
  end

  test "a finished search shows the pages it found", %{conn: conn, sid: sid} do
    digest = "Answer: The RAV4.\n\n1. Best sellers (https://www.cars.example/top)\nThe RAV4 won."
    args = %{"query" => "best car", "search_id" => 1, "failed" => false}
    add(sid, %{role: "event", tool_name: "web_search", tool_args: args, content: digest})

    {:ok, view, _html} = live(conn, ~p"/s/#{sid}")
    link = "#reader .reader-pages a[href='https://www.cars.example/top'][rel~=noopener]"
    assert has_element?(view, link, "Best sellers")
    assert has_element?(view, link, "cars.example")
  end

  test "a search on top opens in the reader while it runs, and after", %{conn: conn, sid: sid} do
    answer = say(sid, "assistant", "I'm looking.")
    search = Searches.start(sid, "best car")
    {:ok, view, _html} = live(conn, ~p"/s/#{sid}")

    view |> element("#search-#{search.id} .see") |> render_click()
    assert has_element?(view, "#search-#{search.id}.on")
    assert has_element?(view, "#reader .reader-title", "Searching the web")
    assert has_element?(view, "#reader .reader-text", "best car")
    refute has_element?(view, "#transcript [aria-selected=true]")

    digest = "1. Best sellers (https://cars.example/top)"
    Searches.finish(search, {:ok, %{provider: "tavily", digest: digest}})
    _ = :sys.get_state(view.pid)
    assert has_element?(view, "#reader .reader-title", ~r/^\s*Found 1 page in \d+\.\d s\s*$/)
    assert has_element?(view, "#reader a[href='https://cars.example/top']")

    # Once it left the list, the reader is back at the newest line.
    Searches.cancel(Searches.get(sid, search.id))
    _ = :sys.get_state(view.pid)
    assert reading(view) == {answer.id, "I'm looking."}
  end

  test "another conversation starts unfiltered at its newest line", %{
    conn: conn,
    sid: sid,
    project: project
  } do
    say(sid, "user", "One.")
    {:ok, other} = Sessions.create_session(project.id)
    line = say(other.id, "user", "Two.")
    {:ok, view, _html} = live(conn, ~p"/s/#{sid}")
    view |> element("#filter-saved") |> render_click()

    view |> element("#rail #session-#{other.id}") |> render_click()
    assert has_element?(view, "#filter-all[aria-pressed=true]")
    assert reading(view) == {line.id, "Two."}
  end

  test "days and times are the browser's", %{conn: conn, sid: sid} do
    message = say(sid, "user", "Late.")
    at = ~U[2020-03-01 22:30:00.000000Z]
    Repo.update_all(from(m in Message, where: m.id == ^message.id), set: [inserted_at: at])

    for {offset, day, time} <- [
          {0, "1 March 2020", "22:30"},
          {240, "2 March 2020", "02:30"},
          {-90, "1 March 2020", "21:00"},
          {"240", "1 March 2020", "22:30"}
        ] do
      {:ok, view, _html} =
        conn |> put_connect_params(%{"utc_offset" => offset}) |> live(~p"/s/#{sid}")

      assert has_element?(view, "#transcript .day", day)
      assert has_element?(view, "#reader .reader-title", "You said at #{time}")
    end

    say(sid, "user", "Now.")
    {:ok, view, _html} = live(conn, ~p"/s/#{sid}")
    assert has_element?(view, "#transcript .day", "Today")
  end

  test "a new day turns Today into Yesterday" do
    message = %Message{id: 1, role: "user", content: "Hi.", inserted_at: ~U[2026-12-22 10:00:00Z]}

    for {today, label} <- [{~D[2026-12-22], "Today"}, {~D[2026-12-23], "Yesterday"}] do
      html =
        render_component(&IexcatWeb.Activity.activity/1,
          transcript: [message],
          summary: "",
          searches: [],
          telling: nil,
          replaying: nil,
          saying: [],
          filter: :all,
          reading: nil,
          utc_offset: 0,
          today: today
        )

      assert html |> LazyHTML.from_fragment() |> LazyHTML.query(".day") |> LazyHTML.text() =~
               label
    end
  end

  test "the open tab stays after a lost connection", %{conn: conn, sid: sid} do
    for {sent, tab} <- [{"transcript", "transcript"}, {"memory", "memory"}, {"x", "notes"}] do
      {:ok, view, _html} = conn |> put_connect_params(%{"tab" => sent}) |> live(~p"/s/#{sid}")
      assert has_element?(view, "#side[data-tab=#{tab}]")
    end
  end

  defp say(sid, role, content), do: add(sid, %{role: role, content: content})

  defp add(sid, attrs) do
    {:ok, message} = Sessions.add_message(sid, attrs)
    message
  end

  # The chosen line and the text in the reader.
  defp reading(view) do
    document = view |> element("#p-transcript") |> render() |> LazyHTML.from_fragment()

    ["msg-" <> id] =
      document |> LazyHTML.query("[aria-selected=true]") |> LazyHTML.attribute("id")

    {String.to_integer(id), document |> LazyHTML.query(".reader-text") |> LazyHTML.text()}
  end
end
