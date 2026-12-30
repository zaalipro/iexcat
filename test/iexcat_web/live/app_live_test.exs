defmodule IexcatWeb.AppLiveTest do
  use IexcatWeb.ConnCase

  import Phoenix.LiveViewTest

  alias Iexcat.{Auth, Projects, Sessions, Settings}
  alias Iexcat.Voice.Tools

  setup %{conn: conn} do
    {:ok, conn: init_test_session(conn, auth_gen: Auth.generation())}
  end

  defp project_with_session(name) do
    {:ok, project} = Projects.create_project(name)
    {:ok, session} = Sessions.create_session(project.id)
    {project, session}
  end

  test "signed-in root with no projects shows the empty state", %{conn: conn} do
    {:ok, view, html} = live(conn, ~p"/")

    assert html =~ "Create your first project"
    assert has_element?(view, "#empty-state")
    assert has_element?(view, "#new-project-empty")
    refute has_element?(view, "#rail .proj")
  end

  test "a tab left open during an update loads the page again", %{conn: conn} do
    {_project, session} = project_with_session("Update")
    latest = %{"assets/js/app.js" => "assets/js/app-new.js"}
    Phoenix.Config.put(IexcatWeb.Endpoint, :cache_static_manifest_latest, latest)

    on_exit(fn ->
      Phoenix.Config.put(IexcatWeb.Endpoint, :cache_static_manifest_latest, nil)
    end)

    open = fn path, script ->
      conn
      |> put_connect_params(%{"_track_static" => ["http://localhost/assets/js/#{script}?vsn=d"]})
      |> live(path)
    end

    for path <- [~p"/s/#{session.id}", ~p"/settings"] do
      assert {:error, {:redirect, %{to: ^path}}} = open.(path, "app-old.js")
    end

    assert {:ok, _view, _html} = open.(~p"/s/#{session.id}", "app-new.js")
  end

  test "creating a project opens its first session", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/")

    view
    |> form("#new-project-empty", project: %{name: "TikTok recommendation"})
    |> render_submit()

    assert [project] = Projects.list_projects()
    assert project.name == "TikTok recommendation"
    assert [session] = Sessions.list_sessions(project.id)
    assert_patch(view, ~p"/s/#{session.id}")

    assert has_element?(view, "#rail #project-#{project.id}", "TikTok recommendation")
    assert has_element?(view, "#rail #session-#{session.id}.on", "New session")
    assert has_element?(view, "#orb[data-state=idle]")
    refute has_element?(view, "#empty-state")
  end

  test "closing a conversation leads to the recent ones and a new one", %{conn: conn} do
    {_project, older} = project_with_session("Alpha")
    {:ok, _} = Sessions.add_message(older.id, %{role: "user", content: "Hello"})
    {beta, session} = project_with_session("Beta")
    {:ok, _} = Sessions.add_message(session.id, %{role: "user", content: "Hello"})
    {:ok, unused} = Sessions.create_session(beta.id)

    {:ok, view, _html} = live(conn, ~p"/s/#{session.id}")
    assert has_element?(view, "#close-session-phone")
    view |> element("#close-session") |> render_click()
    assert_patch(view, ~p"/start")

    assert has_element?(view, "#start-page #recent-#{session.id}", "Beta")
    assert has_element?(view, "#start-page #recent-#{older.id}", "Alpha")
    refute has_element?(view, "#recent-#{unused.id}")

    for id <- ~w(empty-state close-session close-session-phone start-session composer),
        do: refute(has_element?(view, "##{id}"))

    # Settings opens over it and closes to it.
    view |> element("#rail-settings") |> render_click()
    assert has_element?(view, "#start-page")
    view |> element("#settings-backdrop") |> render_click()
    assert_patch(view, ~p"/start")

    view |> element("#recent-#{older.id}") |> render_click()
    assert_patch(view, ~p"/s/#{older.id}")
    refute has_element?(view, "#start-page")
  end

  test "a conversation closed during its answer leaves nothing of it on the next screens", %{
    conn: conn
  } do
    {_project, session} = project_with_session("Alpha")
    {:ok, _} = Sessions.add_message(session.id, %{role: "user", content: "Hello"})
    {:ok, other} = Sessions.create_session(session.project_id)
    {:ok, view, _html} = live(conn, ~p"/s/#{session.id}")

    answering = fn ->
      send(view.pid, {:state, :chatting})
      send(view.pid, {:text_delta, session.id, "Half an ans"})
      assert has_element?(view, "#chat-progress", "Half an ans")
    end

    answering.()
    view |> element("#close-session") |> render_click()
    refute has_element?(view, ".chat-open")

    # Sent before the page stopped listening to that conversation.
    send(view.pid, {:state, :speaking})
    assert has_element?(view, "#orb[data-state=idle]")

    view |> element("#recent-#{session.id}") |> render_click()
    refute has_element?(view, "#p-transcript", "Half an ans")

    answering.()
    view |> element("#rail #session-#{other.id}") |> render_click()
    refute has_element?(view, "#p-transcript", "Half an ans")
  end

  test "the start page names days as the browser has them" do
    now = DateTime.utc_now()
    session = %Sessions.Session{id: 1, title: "Late", updated_at: DateTime.add(now, -120)}
    # Two minutes ago was yesterday for a browser one minute past its midnight.
    to_midnight = 1440 - now.hour * 60 - now.minute
    yesterday = Calendar.strftime(now, "%a")

    for {utc_offset, label} <- [{to_midnight + 1, yesterday}, {to_midnight + 10, "Today"}] do
      html =
        render_component(&IexcatWeb.WorkspaceComponents.start_page/1,
          recent: [session],
          projects: [],
          utc_offset: utc_offset
        )

      assert html =~ "<time>#{label}</time>"
    end
  end

  test "New session is in the header, and on the start page for the project used last", %{
    conn: conn
  } do
    {_alpha, _} = project_with_session("Alpha")
    {beta, session} = project_with_session("Beta")
    {:ok, _} = Sessions.add_message(session.id, %{role: "user", content: "Hello"})
    {:ok, view, _html} = live(conn, ~p"/s/#{session.id}")

    view |> element("#start-session") |> render_click()
    assert [first] = Sessions.list_sessions(beta.id) -- [Sessions.get_session(session.id)]
    assert_patch(view, ~p"/s/#{first.id}")
    {:ok, _} = Sessions.add_message(first.id, %{role: "user", content: "Hello"})

    {:ok, view, _html} = live(conn, ~p"/start")
    view |> element("#start-new-session") |> render_click()
    [newest | _] = Enum.sort_by(Sessions.list_sessions(beta.id), & &1.id, :desc)
    assert newest.id > first.id
    assert_patch(view, ~p"/s/#{newest.id}")
  end

  test "the start page without projects asks for the first one", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/start")
    assert has_element?(view, "#empty-state #new-project-empty")
    refute has_element?(view, "#start-page")
  end

  test "a session offers a text composer without requiring voice setup", %{conn: conn} do
    {_project, session} = project_with_session("Chat")
    {:ok, view, _} = live(conn, ~p"/s/#{session.id}")
    assert has_element?(view, "#chat-form textarea#chat-input")
    assert has_element?(view, "#chat-form #chat-send[type=submit]")

    send(view.pid, {:state, :chatting})
    send(view.pid, {:text_delta, session.id, "First"})
    send(view.pid, {:text_delta, session.id, " draft"})
    assert has_element?(view, "#chat-thread #chat-progress", "First draft")
    send(view.pid, {:state, :idle})
    refute has_element?(view, "#chat-progress")
    assert has_element?(view, "#chat-thread")
    send(view.pid, {:state, :listening})
    refute has_element?(view, "#chat-thread")
  end

  test "a text fallback stays readable after voice resumes or push-to-talk ends", %{conn: conn} do
    {_, session} = project_with_session("Fallback")
    {:ok, view, _} = live(conn, ~p"/s/#{session.id}")

    for state <- [:listening, :idle] do
      send(view.pid, {:state, :thinking})

      {:ok, reply} =
        Sessions.add_message(session.id, %{role: "assistant", content: "Full answer."})

      send(view.pid, {:state, state})
      send(view.pid, {:text_fallback, session.id + 1})
      refute has_element?(view, "#chat-thread")
      send(view.pid, {:text_fallback, session.id})
      assert has_element?(view, "#chat-message-#{reply.id}", "Full answer.")
      assert has_element?(view, "#orb[data-state=#{state}]")
      refute has_element?(view, "#groq-mouth-error")
    end
  end

  test "session exposes device choices and independent sidebar toggles", %{conn: conn} do
    {_project, session} = project_with_session("Controls")
    {:ok, view, _} = live(conn, ~p"/s/#{session.id}")
    assert has_element?(view, "#rail-toggle[aria-controls=rail]")
    assert has_element?(view, "#pane-toggle[aria-controls=side]")
    assert has_element?(view, "#audio-devices #microphone-device")
    assert has_element?(view, "#audio-devices #speaker-device")
    assert has_element?(view, "#pause[aria-label='Start voice mode']")

    send(view.pid, {:state, :listening})
    assert has_element?(view, "#pause[aria-label='Stop voice mode']")
  end

  test "sidebars and shortcuts sync across open sessions and fresh sign-ins", %{conn: conn} do
    {_, session} = project_with_session("Shared")
    {:ok, laptop, _} = live(conn, ~p"/s/#{session.id}")
    {:ok, phone, _} = live(conn, ~p"/settings")
    laptop |> element("#rail-toggle") |> render_click()
    assert has_element?(phone, "#rail-toggle[aria-expanded=false]")
    assert has_element?(phone, "#pane-toggle[aria-expanded=true]")
    render_hook(phone, "save_shortcut", %{"action" => "hold", "binding" => "Ctrl+KeyB"})
    assert has_element?(laptop, "#talk[data-settings*='Ctrl+KeyB']")
    {:ok, fresh, _} = live(conn, ~p"/settings")
    assert has_element?(fresh, "#rail-toggle[aria-expanded=false][aria-label='Show projects']")
    assert has_element?(fresh, "#voice-shortcuts[data-hold='Ctrl+KeyB']")
    assert has_element?(fresh, "#shortcut-push-to-talk", "Ctrl + B")
    fresh |> element("#pane-toggle") |> render_click()
    assert has_element?(laptop, "#pane-toggle[aria-expanded=false]")
    assert has_element?(laptop, "#rail-toggle[aria-expanded=false]")
  end

  test "device selections persist on the server but never follow another browser", %{conn: conn} do
    {_, session} = project_with_session("Devices")
    laptop = get(conn, ~p"/s/#{session.id}")
    assert laptop.resp_cookies["_iexcat_device"].http_only
    {:ok, view, _} = live(recycle(laptop), ~p"/s/#{session.id}")

    for {kind, id} <- [{"microphone", "desk-mic"}, {"speaker", "headset"}] do
      render_hook(view, "save_device", %{"kind" => kind, "value" => id, "device_id" => "forged"})
    end

    render_hook(view, "echo_hint_seen", %{})
    {:ok, same, _} = live(recycle(laptop), ~p"/s/#{session.id}")

    assert has_element?(
             same,
             "#audio-devices[data-microphone='desk-mic'][data-speaker='headset']"
           )

    refute Map.has_key?(Settings.get()["devices"], "forged")
    {:ok, phone, _} = live(conn, ~p"/s/#{session.id}")
    assert has_element?(phone, "#audio-devices[data-microphone=''][data-speaker='']")
    refute has_element?(phone, "#talk[data-settings*='desk-mic']")
    render_hook(phone, "save_device", %{"kind" => "speaker", "value" => "phone"})
    assert has_element?(same, "#audio-devices[data-speaker='headset']")
    render_hook(same, "save_device", %{"kind" => "speaker", "value" => ""})
    assert has_element?(view, "#audio-devices[data-microphone='desk-mic'][data-speaker='']")
  end

  test "preference events cannot write arbitrary settings or duplicate shortcuts", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/settings")
    initial = Settings.get()

    for {action, binding} <- [
          {"hold", "Alt+KeyV"},
          {"toggle", "bad key"},
          {"brain", "KeyA"},
          {"hold", nil}
        ] do
      render_hook(view, "save_shortcut", %{"action" => action, "binding" => binding})
    end

    for {kind, value} <- [
          {"brain", "oops"},
          {"speaker", String.duplicate("x", 1025)},
          {"microphone", %{}}
        ] do
      render_hook(view, "save_device", %{"kind" => kind, "value" => value})
    end

    assert Settings.get() == initial
    render_hook(view, "save_shortcut", %{"action" => "hold", "binding" => ""})
    assert has_element?(view, "#voice-shortcuts[data-hold='']")
    render_hook(view, "reset_shortcuts", %{})
    assert has_element?(view, "#voice-shortcuts[data-hold='Space'][data-toggle='Alt+KeyV']")
  end

  test "the text size steps from the menu and from Settings, up to its ends", %{conn: conn} do
    {_, session} = project_with_session("Size")
    {:ok, view, _} = live(conn, ~p"/s/#{session.id}")
    {:ok, settings, _} = live(conn, ~p"/settings")
    assert has_element?(view, "#app[style='--text-size: 1.0']")

    view |> element("#menu-text-size button[phx-value-by='1']") |> render_click()
    assert has_element?(view, "#app[style='--text-size: 1.15']")
    assert has_element?(settings, "#look-text-size output", "115%")

    smaller = element(settings, "#look-text-size button[phx-value-by='-1']")
    for _ <- 1..5, do: render_click(smaller)
    assert has_element?(settings, "#look-text-size button[phx-value-by='-1'][aria-disabled=true]")
    assert has_element?(view, "#menu-text-size output", "85%")

    larger = element(settings, "#look-text-size button[phx-value-by='1']")
    for _ <- 1..9, do: render_click(larger)
    assert has_element?(view, "#menu-text-size button[phx-value-by='1'][aria-disabled=true]")
    assert has_element?(view, "#app[style='--text-size: 2.0']")
  end

  test "rail lists projects and sessions", %{conn: conn} do
    {tiktok, hooks} = project_with_session("TikTok recommendation")
    {:ok, hooks} = Sessions.rename_session(hooks, "Hook ideas for January")
    {:ok, schedule} = Sessions.create_session(tiktok.id)
    {:ok, schedule} = Sessions.rename_session(schedule, "Posting schedule")
    {saas, saas_session} = project_with_session("Rising SaaS ideas")

    # The root opens the most recently updated session.
    assert {:error, {:live_redirect, %{to: to}}} = live(conn, ~p"/")
    assert to == ~p"/s/#{saas_session.id}"
    # So does an address that names no session.
    assert {:error, {:live_redirect, %{to: "/"}}} = live(conn, "/s/#{saas_session.id}x")

    {:ok, view, _html} = live(conn, ~p"/s/#{hooks.id}")

    assert has_element?(view, "#rail #project-#{tiktok.id}", "TikTok recommendation")
    assert has_element?(view, "#rail #project-#{tiktok.id}", "2 sessions")
    assert has_element?(view, "#rail #project-#{saas.id}", "Rising SaaS ideas")
    assert has_element?(view, "#rail #session-#{hooks.id}.on", "Hook ideas for January")
    assert has_element?(view, "#rail #session-#{schedule.id}", "Posting schedule")
    assert has_element?(view, "#rail #new-session", "New session")
    # Only the selected project is expanded.
    refute has_element?(view, "#rail #session-#{saas_session.id}")

    view |> element("#rail #session-#{schedule.id}") |> render_click()
    assert_patch(view, ~p"/s/#{schedule.id}")
    assert has_element?(view, "#rail #session-#{schedule.id}.on")

    view |> element("#rail #new-session") |> render_click()
    assert [newest | _] = Sessions.list_sessions(tiktok.id)
    assert newest.title == "New session"
    assert_patch(view, ~p"/s/#{newest.id}")
  end

  test "the talk screen directs to the first setting a turn still needs", %{conn: conn} do
    {_project, session} = project_with_session("TikTok recommendation")

    direction = fn ->
      {:ok, view, _html} = live(conn, ~p"/s/#{session.id}")
      if has_element?(view, "#key-direction"), do: view |> element("#key-direction") |> render()
    end

    assert direction.() =~ "Add a Groq key in Settings to start talking."

    :ok = Settings.put_secret("groq", "gsk_direction_test")
    assert direction.() =~ "Choose a Brain endpoint and model in Settings to start talking."

    :ok = Settings.put(["brain", "base_url"], "https://api.groq.com/openai/v1")
    :ok = Settings.put(["brain", "model"], "qwen/qwen3.8-27b")
    assert direction.() =~ "Add an ElevenLabs key in Settings so replies can be spoken."

    :ok = Settings.put(["mouth", "provider"], "groq")
    assert direction.() == nil
  end

  test "a Cohere Ears without a key directs to a Cohere key", %{conn: conn} do
    {_project, session} = project_with_session("Cohere ears")

    direction = fn ->
      {:ok, view, _html} = live(conn, ~p"/s/#{session.id}")
      if has_element?(view, "#key-direction"), do: view |> element("#key-direction") |> render()
    end

    :ok = Settings.put(["ears", "provider"], "cohere")
    assert direction.() =~ "Add a Cohere key in Settings to start talking."

    :ok = Settings.put_secret("cohere", "co-direction-test-0000")
    assert direction.() =~ "Choose a Brain endpoint and model in Settings to start talking."
  end

  test "a session renames from either title field, and a cleared title keeps the old one", %{
    conn: conn
  } do
    {_project, session} = project_with_session("TikTok recommendation")
    {:ok, view, _html} = live(conn, ~p"/s/#{session.id}")

    view |> element("#session-title-phone") |> render_blur(%{"value" => "Posting schedule"})
    assert Sessions.get_session!(session.id).title == "Posting schedule"

    view |> element("#session-title") |> render_blur(%{"value" => "  "})
    assert Sessions.get_session!(session.id).title == "Posting schedule"
    assert has_element?(view, "#session-title[value='Posting schedule'][data-rev='1']")
  end

  test "editing notes writes AGENTS.md", %{conn: conn} do
    {project, session} = project_with_session("TikTok recommendation")
    {:ok, view, _html} = live(conn, ~p"/s/#{session.id}")

    new = "# TikTok recommendation\n\nBe blunt. Suggest, don't lecture.\n"
    view |> element("#notes") |> render_blur(%{"value" => new})

    assert Projects.read_notes(project) == new
  end

  test "blurring notes without typing keeps the assistant's edit made while focused", %{
    conn: conn
  } do
    {project, session} = project_with_session("TikTok recommendation")
    {:ok, view, _html} = live(conn, ~p"/s/#{session.id}")
    seen = Projects.read_notes(project)

    view |> element("#notes") |> render_focus(%{"value" => seen})
    :ok = Projects.write_notes(project, seen <> "\nPost at 7pm.\n")
    view |> element("#notes") |> render_blur(%{"value" => seen})

    assert Projects.read_notes(project) == seen <> "\nPost at 7pm.\n"

    view |> element("#notes") |> render_focus(%{"value" => seen <> "\nPost at 7pm.\n"})
    view |> element("#notes") |> render_blur(%{"value" => "Mine now.\n"})
    assert Projects.read_notes(project) == "Mine now.\n"
  end

  test "an edit to Memory keeps the lines the assistant saved while it was focused", %{
    conn: conn
  } do
    {project, session} = project_with_session("TikTok recommendation")
    :ok = Projects.write_memory(project, "- Posts go out at 7pn\n")
    {:ok, view, _html} = live(conn, ~p"/s/#{session.id}")

    view |> element("#memory") |> render_focus(%{"value" => "- Posts go out at 7pn\n"})
    :ok = Projects.append_memory(project, "7pm posts outperform mornings")
    view |> element("#memory") |> render_blur(%{"value" => "- Posts go out at 7pm"})

    assert Projects.read_memory(project) ==
             "- Posts go out at 7pm\n- 7pm posts outperform mornings\n"

    assert view |> element("#memory") |> render() =~ "7pm posts outperform mornings"
  end

  test "an edit to Notes doesn't overwrite notes the assistant rewrote while it was focused",
       %{conn: conn} do
    {project, session} = project_with_session("TikTok recommendation")
    :ok = Projects.write_notes(project, "Be blunt.\n")
    {:ok, view, _html} = live(conn, ~p"/s/#{session.id}")

    view |> element("#notes") |> render_focus(%{"value" => "Be blunt.\n"})
    :ok = Projects.write_notes(project, "Be blunt. Post at 7pm.\n")
    html = view |> element("#notes") |> render_blur(%{"value" => "Be blunt and brief.\n"})

    assert Projects.read_notes(project) == "Be blunt. Post at 7pm.\n"
    assert html =~ "your edit wasn&#39;t saved"
    assert view |> element("#notes") |> render() =~ "Post at 7pm."
  end

  test "assistant memory change refreshes the Memory tab", %{conn: conn} do
    {project, session} = project_with_session("TikTok recommendation")
    {:ok, view, _html} = live(conn, ~p"/s/#{session.id}")

    view |> element("#tab-memory") |> render_click()
    refute view |> element("#memory") |> render() =~ "7pm posts outperform mornings"

    :ok = Projects.append_memory(project, "7pm posts outperform mornings")

    assert view |> element("#memory") |> render() =~ "7pm posts outperform mornings"
  end

  # LiveView never patches a focused field. The LiveFile hook shows the new
  # text anyway when the user hasn't typed, then sends focus_* again so the
  # line the assistant saved isn't added a second time on blur.
  test "a focused Memory field refreshed by its hook merges the user's typing once", %{
    conn: conn
  } do
    {project, session} = project_with_session("TikTok recommendation")
    {:ok, view, _html} = live(conn, ~p"/s/#{session.id}")
    assert has_element?(view, "#memory[phx-hook='LiveFile']")
    assert has_element?(view, "#notes[phx-hook='LiveFile']")

    view |> element("#memory") |> render_focus(%{"value" => ""})
    :ok = Projects.append_memory(project, "12345")
    render_hook(view, "focus_memory", %{"value" => "- 12345\n"})
    view |> element("#memory") |> render_blur(%{"value" => "- 12345\n- mine"})

    assert Projects.read_memory(project) == "- 12345\n- mine"
  end

  test "Activity shows the summary after compaction", %{conn: conn} do
    {_project, session} = project_with_session("TikTok recommendation")

    for {role, content} <- [
          {"user", "What hooks worked best last week?"},
          {"assistant", "Before-and-after openers held people longest."},
          {"user", "Remember that the 7pm ones did better too."},
          {"assistant", "Got it. I'll keep posting times in mind from now on."}
        ] do
      {:ok, _} = Sessions.add_message(session.id, %{role: role, content: content})
    end

    ids = session.id |> Sessions.active_messages() |> Enum.take(2) |> Enum.map(& &1.id)
    :ok = Sessions.compact(session.id, ids, "The user asked which hooks worked best.")

    {:ok, view, _html} = live(conn, ~p"/s/#{session.id}")
    view |> element("#tab-transcript") |> render_click()

    line = "Earlier turns were summarized to save space"
    assert has_element?(view, "#transcript #msg-summary", line)
    assert has_element?(view, "#transcript .entry", "Got it. I'll keep posting times in mind")

    view |> element("#msg-summary") |> render_click()
    assert has_element?(view, "#reader .reader-text", "The user asked which hooks worked best.")
  end

  # A memory or notes row is labelled by its result (Tools.run/3): a refused
  # call, or one with bad arguments, saved nothing.
  test "the transcript says whether memory and notes were saved", %{conn: conn} do
    {project, session} = project_with_session("TikTok recommendation")
    {:ok, memory_saved, _toast} = Tools.run(project, "save_memory", %{"text" => "7pm wins."})
    {:ok, notes_updated, _toast} = Tools.run(project, "update_notes", %{"content" => "# Notes"})
    {:error, bad_arguments} = Tools.run(project, "update_notes", %{"content" => 42})

    [saved, refused, updated, invalid] =
      for {name, content} <- [
            {"save_memory", memory_saved},
            {"save_memory", "There is no tool called save_memory."},
            {"update_notes", notes_updated},
            {"update_notes", bad_arguments}
          ] do
        {:ok, row} =
          Sessions.add_message(session.id, %{
            role: "tool",
            tool_name: name,
            tool_args: %{},
            content: content
          })

        row
      end

    {:ok, view, _html} = live(conn, ~p"/s/#{session.id}")
    view |> element("#tab-transcript") |> render_click()

    assert has_element?(view, "#transcript #msg-#{saved.id}.is-saved", "Saved to memory")
    assert has_element?(view, "#transcript #msg-#{refused.id}.is-failed", "Memory not saved")
    refute has_element?(view, "#msg-#{refused.id}", "Saved to memory")
    assert has_element?(view, "#transcript #msg-#{updated.id}.is-notes", "Notes updated")
    assert has_element?(view, "#transcript #msg-#{invalid.id}.is-failed", "Notes not updated")
    refute has_element?(view, "#msg-#{invalid.id}", "Notes updated")
  end

  test "live socket refuses a session from an old generation", %{conn: conn} do
    conn = get(conn, ~p"/")
    assert html_response(conn, 200) =~ "Create your first project"

    :ok = Auth.rotate_generation()

    assert {:error, {:redirect, %{to: "/login"}}} = live(conn)
  end

  test "live mount without a signed-in session redirects to /login" do
    assert {:error, {:redirect, %{to: "/login"}}} = live(build_conn(), ~p"/")
  end
end
