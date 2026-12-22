defmodule IexcatWeb.SidebarMenuTest do
  @moduledoc """
  The rail's and the phone sheet's context menu, rename in place, pins and
  deletes. The menu runs in the browser (assets/js/sidebar_menu.js): these
  tests push the events it sends, as `render_hook/3` does for any hook, and
  check the page through element ids.
  """
  use IexcatWeb.ConnCase

  import Phoenix.LiveViewTest

  alias Iexcat.{Auth, Projects, Sessions}

  setup %{conn: conn} do
    {:ok, conn: init_test_session(conn, auth_gen: Auth.generation())}
  end

  # Sessions are created oldest first, so the rail lists them newest first.
  defp project_with_sessions(name, titles) do
    {:ok, project} = Projects.create_project(name)

    sessions =
      for title <- titles do
        {:ok, session} = Sessions.create_session(project.id)
        {:ok, session} = Sessions.rename_session(session, title)
        session
      end

    {project, sessions}
  end

  # The ids of the elements matching `selector`, top to bottom.
  defp ids_in(view, selector) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(selector)
    |> LazyHTML.attribute("id")
  end

  defp session_ids(sessions), do: Enum.map(sessions, &"session-#{&1.id}")
  defp project_ids(projects), do: Enum.map(projects, &"project-#{&1.id}")

  defp edit_name(view, kind, id),
    do: render_hook(view, "edit_name", %{"kind" => kind, "id" => id})

  test "every project and session in the rail and the sheet opens the one menu", %{conn: conn} do
    {project, [session]} = project_with_sessions("Menus", ["Hooks"])
    {:ok, view, _html} = live(conn, ~p"/s/#{session.id}")

    assert has_element?(
             view,
             "#sidebar-menu[role=menu][phx-hook=SidebarMenu][phx-update=ignore]"
           )

    for item <- ~w(menu-rename menu-pin menu-new-session menu-delete) do
      assert has_element?(view, "#sidebar-menu ##{item}[role=menuitem]")
    end

    assert has_element?(view, "#menu-pin .hero-pin")
    assert has_element?(view, "#menu-new-session[data-kind=project]")

    for id <- ["project-#{project.id}", "sheet-project-#{project.id}"] do
      assert has_element?(
               view,
               "##{id}[data-menu=project][data-id='#{project.id}'][data-pinned=false][data-sessions='1']"
             )
    end

    for id <- ["session-#{session.id}", "sheet-session-#{session.id}"] do
      assert has_element?(
               view,
               "##{id}[data-menu=session][data-id='#{session.id}'][data-pinned=false]"
             )
    end

    # Every one the keyboard can reach says how to open it. The open project's
    # heading in the sheet can't be focused.
    for id <- ["project-#{project.id}", "session-#{session.id}", "sheet-session-#{session.id}"] do
      assert has_element?(view, "button##{id}[aria-keyshortcuts='Shift+F10']")
    end

    {other, _} = project_with_sessions("Closed", ["T"])
    assert has_element?(view, "button#sheet-project-#{other.id}[aria-keyshortcuts='Shift+F10']")
    refute has_element?(view, "div#sheet-project-#{project.id}[aria-keyshortcuts]")
  end

  describe "rename in place" do
    test "any session, not only the open one: Enter saves, an empty name keeps the old one",
         %{conn: conn} do
      {_project, [other, open]} = project_with_sessions("Rename", ["Other one", "Open one"])
      {:ok, view, _html} = live(conn, ~p"/s/#{open.id}")

      # What a double-click on the name, or the menu's Rename, sends.
      edit_name(view, "session", other.id)
      refute has_element?(view, "#session-#{other.id}")

      assert has_element?(
               view,
               "#rename-session-#{other.id}-input[value='Other one'][data-rename]"
             )

      assert has_element?(view, "#sheet-rename-session-#{other.id}-input")

      view
      |> form("#rename-session-#{other.id}", %{"name" => "Posting schedule"})
      |> render_submit()

      assert Sessions.get_session!(other.id).title == "Posting schedule"
      refute has_element?(view, "#rename-session-#{other.id}")
      assert has_element?(view, "#session-#{other.id}", "Posting schedule")
      assert has_element?(view, "#session-#{open.id}.on")
      assert ids_in(view, "#rail .sess[data-menu]") == session_ids([open, other])

      # The blur as the field leaves the page saves nothing more.
      render_hook(view, "rename_session", %{"id" => other.id, "value" => "Stale"})
      assert Sessions.get_session!(other.id).title == "Posting schedule"

      edit_name(view, "session", other.id)
      view |> form("#rename-session-#{other.id}", %{"name" => "   "}) |> render_submit()
      assert Sessions.get_session!(other.id).title == "Posting schedule"
      assert has_element?(view, "#session-#{other.id}", "Posting schedule")
    end

    test "blur saves and Escape cancels; the open session's title follows", %{conn: conn} do
      {_project, [session]} = project_with_sessions("Blur", ["First"])
      {:ok, view, _html} = live(conn, ~p"/s/#{session.id}")

      edit_name(view, "session", session.id)

      view
      |> element("#rename-session-#{session.id}-input")
      |> render_keydown(%{"key" => "Escape"})

      refute has_element?(view, "#rename-session-#{session.id}")
      # The blur that follows Escape doesn't save what was typed.
      render_hook(view, "rename_session", %{"id" => session.id, "value" => "Typed, then Escape"})
      assert Sessions.get_session!(session.id).title == "First"

      edit_name(view, "session", session.id)

      view
      |> element("#rename-session-#{session.id}-input")
      |> render_blur(%{"value" => "Blurred"})

      assert Sessions.get_session!(session.id).title == "Blurred"
      assert has_element?(view, "#session-#{session.id}.on", "Blurred")
      assert has_element?(view, "#session-title[value='Blurred']")
      assert page_title(view) =~ "Blurred"
    end

    test "a project renames in place too", %{conn: conn} do
      {project, [session]} = project_with_sessions("Old name", ["Session"])
      {:ok, view, _html} = live(conn, ~p"/s/#{session.id}")

      edit_name(view, "project", project.id)
      assert has_element?(view, "#rename-project-#{project.id}-input[value='Old name']")
      assert has_element?(view, "#sheet-rename-project-#{project.id}-input")
      refute has_element?(view, "#project-#{project.id}")

      view |> form("#rename-project-#{project.id}", %{"name" => "New name"}) |> render_submit()
      assert Projects.get_project!(project.id).name == "New name"
      assert has_element?(view, "#project-#{project.id}.open", "New name")
      assert has_element?(view, "#project-menu", "New name")

      edit_name(view, "project", project.id)
      view |> element("#rename-project-#{project.id}-input") |> render_blur(%{"value" => ""})
      assert Projects.get_project!(project.id).name == "New name"
      assert has_element?(view, "#project-#{project.id}", "New name")
    end

    # A control named "id" shadows the form's own id in the browser, and
    # LiveView's patch then can't take the field off the page after Enter.
    test "the field's form sends the item's id without a control named id", %{conn: conn} do
      {project, [session]} = project_with_sessions("Shadow", ["First"])
      {:ok, view, _html} = live(conn, ~p"/s/#{session.id}")

      for {kind, id} <- [{"session", session.id}, {"project", project.id}] do
        edit_name(view, kind, id)

        for form <- ["#rename-#{kind}-#{id}", "#sheet-rename-#{kind}-#{id}"] do
          assert has_element?(view, "#{form}[phx-value-id='#{id}']")
          refute has_element?(view, "#{form} [name=id]")
        end
      end
    end
  end

  describe "focus after a rename" do
    # Enter saves by the field's blur before its submit (LiveView blurs on
    # submit), so every end of a rename names the item; the hook decides.
    test "saving and Escape name the item in the rail and the sheet, once", %{conn: conn} do
      {project, [session]} = project_with_sessions("Focus", ["First"])
      {:ok, view, _html} = live(conn, ~p"/s/#{session.id}")
      session_ids = ["session-#{session.id}", "sheet-session-#{session.id}"]
      project_ids = ["project-#{project.id}", "sheet-project-#{project.id}"]

      edit_name(view, "session", session.id)
      view |> form("#rename-session-#{session.id}", %{"name" => "Saved"}) |> render_submit()
      assert_push_event(view, "focus_item", %{ids: ^session_ids})

      edit_name(view, "project", project.id)

      view
      |> element("#rename-project-#{project.id}-input")
      |> render_keydown(%{"key" => "Escape"})

      assert_push_event(view, "focus_item", %{ids: ^project_ids})

      edit_name(view, "session", session.id)

      view
      |> element("#rename-session-#{session.id}-input")
      |> render_blur(%{"value" => "Blurred"})

      assert Sessions.get_session!(session.id).title == "Blurred"
      assert_push_event(view, "focus_item", %{ids: ^session_ids})

      # What follows a rename that is over says nothing.
      render_hook(view, "rename_session", %{"id" => session.id, "value" => "Stale"})
      render_hook(view, "cancel_rename", %{})
      refute_push_event(view, "focus_item", %{})
    end
  end

  describe "pins" do
    test "pinned sessions come first with a pin, the latest pin on top", %{conn: conn} do
      {_project, [a, b, c]} = project_with_sessions("Pins", ["A", "B", "C"])
      {:ok, view, _html} = live(conn, ~p"/s/#{a.id}")
      assert ids_in(view, "#rail .sess[data-menu]") == session_ids([c, b, a])

      render_hook(view, "pin_session", %{"id" => to_string(a.id), "pinned" => true})
      render_hook(view, "pin_session", %{"id" => to_string(b.id), "pinned" => true})
      assert ids_in(view, "#rail .sess[data-menu]") == session_ids([b, a, c])
      assert has_element?(view, "#session-#{a.id}[data-pinned=true] .hero-pin")
      assert has_element?(view, "#sheet-session-#{b.id}[data-pinned=true] .hero-pin")
      refute has_element?(view, "#session-#{c.id} .hero-pin")

      render_hook(view, "pin_session", %{"id" => to_string(b.id), "pinned" => false})
      assert ids_in(view, "#rail .sess[data-menu]") == session_ids([a, c, b])
      assert has_element?(view, "#session-#{b.id}[data-pinned=false]")
      refute has_element?(view, "#session-#{b.id} .hero-pin")
    end

    test "pinned projects come first with a pin", %{conn: conn} do
      {one, [session]} = project_with_sessions("One", ["S"])
      {two, _} = project_with_sessions("Two", ["S"])
      {three, _} = project_with_sessions("Three", ["S"])
      {:ok, view, _html} = live(conn, ~p"/s/#{session.id}")
      assert ids_in(view, "#rail .proj") == project_ids([three, two, one])

      render_hook(view, "pin_project", %{"id" => one.id, "pinned" => true})
      assert ids_in(view, "#rail .proj") == project_ids([one, three, two])
      assert has_element?(view, "#project-#{one.id}[data-pinned=true] .hero-pin")
      assert has_element?(view, "#sheet-project-#{one.id} .hero-pin")

      render_hook(view, "pin_project", %{"id" => one.id, "pinned" => "false"})
      assert ids_in(view, "#rail .proj") == project_ids([three, two, one])
      refute has_element?(view, "#project-#{one.id} .hero-pin")
    end
  end

  describe "delete" do
    test "another session goes, the open one stays", %{conn: conn} do
      {project, [other, open]} = project_with_sessions("Delete", ["Other", "Open"])
      {:ok, _} = Sessions.add_message(other.id, %{role: "user", content: "bye"})
      {:ok, view, _html} = live(conn, ~p"/s/#{open.id}")

      render_hook(view, "delete_session", %{"id" => other.id})
      assert Sessions.get_session(other.id) == nil
      assert Sessions.transcript(other.id) == []
      refute has_element?(view, "#session-#{other.id}")
      refute has_element?(view, "#sheet-session-#{other.id}")
      assert has_element?(view, "#session-#{open.id}.on")
      assert has_element?(view, "#project-#{project.id}", "1 session")
    end

    test "the open session goes to the project's next one, the last to a new one",
         %{conn: conn} do
      {project, [older, open]} = project_with_sessions("Delete open", ["Older", "Open"])
      {:ok, view, _html} = live(conn, ~p"/s/#{open.id}")

      render_hook(view, "delete_session", %{"id" => open.id})
      assert_patch(view, ~p"/s/#{older.id}")
      assert has_element?(view, "#session-#{older.id}.on")
      refute has_element?(view, "#session-#{open.id}")

      render_hook(view, "delete_session", %{"id" => older.id})
      assert [fresh] = Sessions.list_sessions(project.id)
      assert fresh.title == "New session"
      assert_patch(view, ~p"/s/#{fresh.id}")
      assert has_element?(view, "#session-#{fresh.id}.on", "New session")
    end

    test "with Settings open, the session behind it is swapped and Settings stays",
         %{conn: conn} do
      {_project, [older, open]} = project_with_sessions("Settings", ["Older", "Open"])
      {:ok, view, _html} = live(conn, ~p"/s/#{open.id}")
      view |> element("#rail-settings") |> render_click()
      assert_patch(view, ~p"/settings")

      render_hook(view, "delete_session", %{"id" => open.id})
      assert has_element?(view, "#settings-panel")
      assert has_element?(view, "#session-#{older.id}.on")
      assert has_element?(view, "#close-settings[href='/s/#{older.id}']")
    end

    test "a late event from a session deleted elsewhere moves the page on", %{conn: conn} do
      {_project, [older, open]} = project_with_sessions("Late", ["Older", "Open"])
      {:ok, view, _html} = live(conn, ~p"/s/#{open.id}")

      # Gone before the page heard about it; its process still had a toast queued.
      Iexcat.Repo.delete!(open)
      send(view.pid, {:toast, "Saved to memory"})
      assert_patch(view, ~p"/s/#{older.id}")
      assert has_element?(view, "#session-#{older.id}.on")
    end

    test "a deleted session's address opens the latest session instead", %{conn: conn} do
      {_project, [kept, gone]} = project_with_sessions("Stale", ["Kept", "Gone"])
      :ok = Sessions.delete_session(gone)

      assert {:error, {:live_redirect, %{to: "/"}}} = live(conn, ~p"/s/#{gone.id}")
      assert {:error, {:live_redirect, %{to: to}}} = live(conn, ~p"/")
      assert to == ~p"/s/#{kept.id}"
    end
  end

  describe "projects" do
    test "the open project's name keeps the open session, so a double-click can rename it",
         %{conn: conn} do
      {project, [older, _newer]} = project_with_sessions("Stay", ["Older", "Newer"])
      {:ok, view, _html} = live(conn, ~p"/s/#{older.id}")

      # The first click of the double-click.
      view |> element("#rail #project-#{project.id}") |> render_click()

      assert has_element?(view, "#session-#{older.id}.on")
      assert has_element?(view, "#session-title[value='Older']")
    end

    test "with Settings open, the open project's name goes back to the open session",
         %{conn: conn} do
      {project, [older, _newer]} = project_with_sessions("Stay", ["Older", "Newer"])
      {:ok, view, _html} = live(conn, ~p"/s/#{older.id}")
      view |> element("#rail-settings") |> render_click()
      assert_patch(view, ~p"/settings")

      view |> element("#rail #project-#{project.id}") |> render_click()

      assert_patch(view, ~p"/s/#{older.id}")
      assert has_element?(view, "#session-#{older.id}.on")
    end

    test "another project's name opens its first session", %{conn: conn} do
      {_open, [session]} = project_with_sessions("Here", ["S"])
      {other, [_older, newer]} = project_with_sessions("There", ["Older", "Newer"])
      {:ok, view, _html} = live(conn, ~p"/s/#{session.id}")

      view |> element("#rail #project-#{other.id}") |> render_click()
      assert_patch(view, ~p"/s/#{newer.id}")
    end

    test "New session starts one in the project the menu is for", %{conn: conn} do
      {_open, [session]} = project_with_sessions("Open", ["S"])
      {other, _} = project_with_sessions("Other", ["T"])
      {:ok, view, _html} = live(conn, ~p"/s/#{session.id}")

      render_hook(view, "new_session", %{"project_id" => other.id})
      assert [newest | _] = Sessions.list_sessions(other.id)
      assert newest.title == "New session"
      assert_patch(view, ~p"/s/#{newest.id}")
      assert has_element?(view, "#project-#{other.id}.open", "2 sessions")
      assert has_element?(view, "#session-#{newest.id}.on")
    end

    test "deleting one removes its sessions and files; the open one moves on; the last leaves the empty state",
         %{conn: conn} do
      {doomed, [doomed_session]} = project_with_sessions("Doomed", ["D"])
      {kept, [kept_session]} = project_with_sessions("Kept", ["K"])
      {:ok, view, _html} = live(conn, ~p"/s/#{kept_session.id}")
      dir = Projects.project_dir(doomed)
      assert File.dir?(dir)

      render_hook(view, "delete_project", %{"id" => doomed.id})
      refute has_element?(view, "#project-#{doomed.id}")
      refute has_element?(view, "#sheet-project-#{doomed.id}")
      assert Sessions.get_session(doomed_session.id) == nil
      refute File.exists?(dir)
      assert has_element?(view, "#session-#{kept_session.id}.on")

      {third, [third_session]} = project_with_sessions("Third", ["T"])
      render_hook(view, "delete_project", %{"id" => kept.id})
      assert_patch(view, ~p"/s/#{third_session.id}")
      assert has_element?(view, "#project-#{third.id}.open")

      render_hook(view, "delete_project", %{"id" => third.id})
      assert_patch(view, ~p"/")
      assert has_element?(view, "#empty-state")
      refute has_element?(view, "#rail .proj")
    end
  end

  test "another tab follows renames, pins, deletes and new projects", %{conn: conn} do
    {_project, [first, second]} = project_with_sessions("Shared", ["First", "Second"])
    {:ok, laptop, _html} = live(conn, ~p"/s/#{second.id}")
    {:ok, phone, _html} = live(conn, ~p"/s/#{second.id}")

    edit_name(laptop, "session", first.id)
    laptop |> form("#rename-session-#{first.id}", %{"name" => "Renamed"}) |> render_submit()
    assert has_element?(phone, "#session-#{first.id}", "Renamed")
    refute has_element?(phone, "#rename-session-#{first.id}")

    render_hook(laptop, "pin_session", %{"id" => first.id, "pinned" => true})
    assert ids_in(phone, "#rail .sess[data-menu]") == session_ids([first, second])

    # The phone's open session is deleted on the laptop: it moves on too.
    render_hook(laptop, "delete_session", %{"id" => second.id})
    assert_patch(phone, ~p"/s/#{first.id}")
    assert has_element?(phone, "#session-#{first.id}.on")

    {:ok, created} = Projects.create_project("Created elsewhere")
    assert has_element?(phone, "#project-#{created.id}", "Created elsewhere")
  end
end
