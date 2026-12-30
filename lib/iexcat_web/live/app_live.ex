defmodule IexcatWeb.AppLive do
  @moduledoc """
  The app shell. One LiveView renders both layouts from the same assigns and
  CSS picks one: the workspace at 1024 px and wider (rail | orb | Notes,
  Memory and Activity pane) and talk first below that (top bar, bottom
  sheets and the pill).

  It follows `"project:<id>"` to refresh notes and memory when the files
  change, and `"session:<id>"` for the orb state, captions and toasts sent by
  the live session process. The session's web searches that are running or
  waiting are at the orb (`#search-progress`) and a list in
  Activity (`#searches`), read again from the database on every
  `{:searches_changed, id}` there; `{:telling, search_id}` says which one is
  being read out, and `{:replaying, message_id}` which saved answer is being
  said again. The voice client (`phx-hook="Voice"`) is attached in the
  browser with `data-token` (a `"voice"` `Phoenix.Token`), `data-session-id`
  and `data-settings` on `#talk`; it also sends their Tell me now and × to
  the session.

  `"workspace"` keeps the rail in step with other tabs: projects and sessions
  created, renamed, pinned or deleted anywhere reload it, and when the open
  session is deleted another one opens (see `sync/1`). The rail's context
  menu (`phx-hook="SidebarMenu"`) pushes `edit_name`, `pin_*`, `delete_*`
  and `new_session`.

  The menu beside Play (`#device-panel`) changes the open conversation's own
  choices (`Sessions.choose/3`); `@talk` is Settings with them laid over. The
  `AudioDevices` hook opens it and runs its microphone and speaker part.
  """
  use IexcatWeb, :live_view

  import IexcatWeb.AttachmentComponents
  import IexcatWeb.WorkspaceComponents

  alias Iexcat.{Attachments, Auth, Catalog, Clock, Projects, Searches, Sessions, Settings}
  alias Iexcat.Providers.Groq
  alias IexcatWeb.Activity

  @filters Map.new(Activity.filters(), fn {key, _label} -> {to_string(key), key} end)
  @tabs %{"notes" => :notes, "memory" => :memory, "transcript" => :transcript}
  @orb_states [:idle, :listening, :thinking, :speaking, :chatting]
  @toast_ms 2_600

  @impl true
  def mount(params, session, socket) do
    # A tab left open during an update joins with its old scripts, which don't
    # fit the new page. A redirect loads the page again with the new ones.
    if static_changed?(socket),
      do: {:ok, redirect(socket, to: current_path(params, socket.assigns.live_action))},
      else: mount_page(session, socket)
  end

  defp current_path(%{"session_id" => id}, _action), do: ~p"/s/#{id}"
  defp current_path(_params, :settings), do: ~p"/settings"
  defp current_path(_params, :index), do: ~p"/"
  defp current_path(_params, :start), do: ~p"/start"

  defp mount_page(session, socket) do
    if connected?(socket) do
      Phoenix.PubSub.subscribe(Iexcat.PubSub, "settings")
      Phoenix.PubSub.subscribe(Iexcat.PubSub, "workspace")
    end

    params = get_connect_params(socket) || %{}
    utc_offset = utc_offset(params)
    set_time_zone(params["time_zone"])

    {:ok,
     socket
     |> assign(
       device_id: Map.fetch!(session, "device_id"),
       projects: [],
       project: nil,
       sessions: [],
       session: nil,
       # The start page's conversations, nil while one is open.
       recent: nil,
       notes: "",
       memory: "",
       transcript: [],
       searches: [],
       # What is unfolded on the main screen: "one" search, "several" or both.
       unfolded: String.split(params["unfolded"] || "several"),
       # The files that wait for the next message.
       pending: [],
       attach_error: nil,
       telling: nil,
       replaying: nil,
       saying: [],
       # After a lost connection, the tab that was open.
       pane_tab: Map.get(@tabs, params["tab"], :notes),
       # Activity: its filter, and the id of the line in its reader (nil for the newest).
       filter: :all,
       reading: nil,
       utc_offset: utc_offset,
       today: Activity.today(utc_offset),
       orb_state: :idle,
       caption: nil,
       chat_open: false,
       chat_progress: "",
       chat_form: to_form(%{"text" => ""}, as: :chat),
       toast: nil,
       voice_token: Phoenix.Token.sign(IexcatWeb.Endpoint, "voice", %{gen: Auth.generation()}),
       voice_settings: "{}",
       direction: nil,
       talk: nil,
       brain: nil,
       # The menu's lists, nil until it is first opened, and those that didn't load.
       models: nil,
       voices: nil,
       failed: [],
       adding_project: false,
       project_form: project_form(),
       # {:session | :project, id} while a rail name is a field (rename_form).
       renaming: nil,
       rename_form: nil,
       topics: [],
       seen: %{},
       files_rev: 0,
       title_rev: 0,
       host: host(socket.host_uri)
     )
     |> allow_upload(:files,
       accept: :any,
       max_entries: Attachments.max_files(),
       max_file_size: Attachments.max_size(),
       chunk_size: 256_000,
       # A slow phone may need longer than the usual 10 s for a chunk.
       chunk_timeout: 60_000,
       auto_upload: true,
       progress: &uploaded/3
     )}
  end

  # The first browser sets the time zone. After that, only Settings does.
  defp set_time_zone(name) do
    if is_binary(name) and Settings.get()["clock"]["time_zone"] == nil do
      if zone = Clock.zone(name), do: Settings.put(["clock", "time_zone"], zone)
    end
  end

  # The server address shown read-only in Settings → Access.
  defp host(%URI{host: host, port: port}) when port in [nil, 80, 443], do: host
  defp host(%URI{host: host, port: port}), do: "#{host}:#{port}"
  defp host(_not_mounted_at_router), do: nil

  @impl true
  def handle_params(%{"session_id" => id}, _uri, socket) do
    case fetch(:session, id) do
      # Deleted (an old tab, a bookmark, Back) or not a number: the root opens the latest one.
      nil -> {:noreply, push_navigate(socket, to: ~p"/", replace: true)}
      session -> {:noreply, socket |> refresh_shell() |> open_session(session)}
    end
  end

  def handle_params(_params, _uri, %{assigns: %{live_action: :index}} = socket) do
    case Sessions.latest_session() do
      nil -> {:noreply, socket |> refresh_shell() |> close_session()}
      latest -> {:noreply, push_navigate(socket, to: ~p"/s/#{latest.id}", replace: true)}
    end
  end

  # Where closing a conversation leads: the recent ones and a new one.
  def handle_params(_params, _uri, %{assigns: %{live_action: :start}} = socket),
    do: {:noreply, socket |> refresh_shell() |> close_session()}

  def handle_params(_params, _uri, %{assigns: %{live_action: :settings}} = socket) do
    socket = refresh_shell(socket)

    socket =
      case {socket.assigns.session, Sessions.latest_session()} do
        {nil, nil} -> close_session(socket)
        # Opened from the start page, which stays behind it.
        {nil, _latest} when is_list(socket.assigns.recent) -> socket
        {nil, latest} -> open_session(socket, latest)
        {_current, _} -> socket
      end

    {:noreply, assign(socket, page_title: "Settings")}
  end

  @impl true
  def handle_event("show_new_project", _params, socket) do
    {:noreply,
     assign(socket, adding_project: !socket.assigns.adding_project, project_form: project_form())}
  end

  def handle_event("new_project", %{"project" => %{"name" => name}}, socket) do
    with {:ok, project} <- Projects.create_project(name),
         {:ok, session} <- Sessions.create_session(project.id) do
      {:noreply,
       socket
       |> assign(adding_project: false, project_form: project_form(), pane_tab: :notes)
       |> push_patch(to: ~p"/s/#{session.id}")}
    else
      {:error, _changeset} ->
        {:noreply, assign(socket, project_form: project_form(name, "Give the project a name."))}
    end
  end

  # The project menu's New session names its project; the rail's and the
  # sheet's buttons use the open one.
  def handle_event("new_session", %{"project_id" => id}, socket) do
    case fetch(:project, id) do
      nil -> {:noreply, sync(socket)}
      project -> {:noreply, new_session(socket, project)}
    end
  end

  def handle_event("new_session", _params, %{assigns: %{project: %{} = project}} = socket) do
    {:noreply, new_session(socket, project)}
  end

  # On the start page no project is open: the one used last gets it.
  def handle_event("new_session", _params, socket) do
    last = Sessions.latest_session() || List.first(Projects.list_projects())

    case last do
      nil -> {:noreply, sync(socket)}
      %{project_id: id} -> handle_event("new_session", %{"project_id" => id}, socket)
      %{id: id} -> handle_event("new_session", %{"project_id" => id}, socket)
    end
  end

  def handle_event("select_session", %{"id" => id}, socket) do
    # As in the mockup, switching to another session shows its transcript.
    {:noreply, socket |> assign(pane_tab: :transcript) |> push_patch(to: ~p"/s/#{id}")}
  end

  # A project opens on its first session in the rail, or a new one. The open
  # one keeps its session, so a double-click on its name only renames it; from
  # Settings, a click goes back to that session.
  def handle_event("select_project", %{"id" => id}, socket) do
    %{project: open, session: session, live_action: action} = socket.assigns
    open_id = open && open.id

    case fetch(:project, id) do
      nil ->
        {:noreply, sync(socket)}

      %{id: ^open_id} when action == :settings ->
        {:noreply, push_patch(socket, to: ~p"/s/#{session.id}")}

      %{id: ^open_id} ->
        {:noreply, socket}

      project ->
        {:ok, session} = Sessions.first_or_create_session(project.id)
        {:noreply, push_patch(socket, to: ~p"/s/#{session.id}")}
    end
  end

  ## Rail: rename in place, pin, delete (the context menu and double-click)

  def handle_event("edit_name", %{"kind" => kind, "id" => id}, socket) do
    kind = kind(kind)

    case fetch(kind, id) do
      nil ->
        {:noreply, socket}

      item ->
        form = to_form(%{"id" => item.id, "name" => name_of(kind, item)})
        {:noreply, assign(socket, renaming: {kind, item.id}, rename_form: form)}
    end
  end

  def handle_event("cancel_rename", _params, socket),
    do: {:noreply, socket |> focus_renamed() |> assign(renaming: nil)}

  # The field in place saves on Enter (name) or blur (value).
  def handle_event("rename_" <> kind, %{"id" => id} = params, socket)
      when kind in ~w(session project) do
    {:noreply, rename_in_place(socket, kind(kind), id, params["name"] || params["value"])}
  end

  def handle_event("pin_" <> kind, %{"id" => id, "pinned" => pinned}, socket)
      when kind in ~w(session project) do
    pinned? = pinned in [true, "true"]

    case {kind, fetch(kind(kind), id)} do
      {_, nil} -> nil
      {"session", session} -> {:ok, _} = Sessions.pin_session(session, pinned?)
      {"project", project} -> {:ok, _} = Projects.pin_project(project, pinned?)
    end

    {:noreply, sync(socket)}
  end

  # The menu asks for a second click first. Deleting the open session or
  # project opens another one (sync/1).
  def handle_event("delete_" <> kind, %{"id" => id}, socket) when kind in ~w(session project) do
    case {kind, fetch(kind(kind), id)} do
      {_, nil} -> :ok
      {"session", session} -> :ok = Sessions.delete_session(session)
      {"project", project} -> :ok = Projects.delete_project(project)
    end

    {:noreply, sync(socket)}
  end

  # The open session's title, above the orb and in the phone's top bar.
  def handle_event("rename_session", params, %{assigns: %{session: %{} = session}} = socket) do
    title = String.trim(params["title"] || params["value"] || "")

    with true <- title not in ["", session.title],
         {:ok, session} <- Sessions.rename_session(session, title) do
      {:noreply,
       assign(socket,
         session: session,
         sessions: Sessions.list_sessions(session.project_id),
         page_title: session.title
       )}
    else
      # A cleared title keeps the stored one, and the field, which may show
      # what the user typed, shows it again.
      _unchanged_or_invalid -> {:noreply, update(socket, :title_rev, &(&1 + 1))}
    end
  end

  # A focused textarea isn't patched, so remember what the user saw when they
  # focused it: a change the assistant made in the meantime is then kept (see
  # save_file/5). The LiveFile hook sends this again when it shows that change.
  def handle_event("focus_" <> kind, %{"value" => seen}, socket) when kind in ~w(notes memory) do
    {:noreply, update(socket, :seen, &Map.put(&1, kind, seen))}
  end

  def handle_event("save_notes", %{"value" => notes}, %{assigns: %{project: %{} = p}} = socket) do
    {:noreply,
     save_file(socket, "notes", notes, Projects.read_notes(p), &Projects.write_notes(p, &1))}
  end

  def handle_event("save_memory", %{"value" => memory}, %{assigns: %{project: %{} = p}} = socket) do
    {:noreply,
     save_file(socket, "memory", memory, Projects.read_memory(p), &Projects.write_memory(p, &1))}
  end

  def handle_event("tab", %{"tab" => tab}, socket) when is_map_key(@tabs, tab) do
    today = Activity.today(socket.assigns.utc_offset)
    {:noreply, assign(socket, pane_tab: Map.fetch!(@tabs, tab), today: today)}
  end

  def handle_event("filter", %{"show" => show}, socket) when is_map_key(@filters, show),
    do: {:noreply, assign(socket, filter: Map.fetch!(@filters, show), reading: nil)}

  # A line of Activity, to read in full. The newest one has no id.
  def handle_event("read", %{"id" => id}, socket),
    do: {:noreply, assign(socket, reading: if(id != "", do: id))}

  def handle_event("toggle_panel", %{"panel" => panel}, socket) when panel in ~w(rail side) do
    :ok = Settings.toggle_panel(panel)
    {:noreply, socket}
  end

  def handle_event("toggle_searches", _params, socket) do
    %{searches: searches, unfolded: unfolded} = socket.assigns
    which = one_or_several(searches)
    unfolded = if which in unfolded, do: List.delete(unfolded, which), else: [which | unfolded]
    {:noreply, assign(socket, unfolded: unfolded)}
  end

  def handle_event("text_size", %{"by" => by}, socket) when by in ~w(-1 1) do
    :ok = Settings.step_text_size(String.to_integer(by))
    {:noreply, socket}
  end

  def handle_event("save_shortcut", %{"action" => action, "binding" => binding}, socket) do
    preference_reply(socket, Settings.save_shortcut(action, binding))
  end

  def handle_event("reset_shortcuts", _, socket) do
    preference_reply(socket, Settings.reset_shortcuts())
  end

  def handle_event("save_device", %{"kind" => kind, "value" => value}, socket) do
    preference_reply(socket, Settings.save_device(socket.assigns.device_id, kind, value))
  end

  def handle_event("echo_hint_seen", _, socket) do
    preference_reply(socket, Settings.save_device(socket.assigns.device_id, "echo_hint", true))
  end

  ## The menu

  def handle_event("open_menu", _params, socket), do: {:noreply, load_menu(socket)}

  # The change comes back as {:workspace_changed}, here as in the other tabs.
  def handle_event(
        "choose",
        %{"_target" => [field]} = params,
        %{assigns: %{session: %{id: id}}} = socket
      ) do
    value = params[field]
    Sessions.choose(id, field, if(field == "voice", do: voice(socket, value), else: value))
    {:noreply, socket}
  end

  # Enter in the form submits it, with nothing changed.
  def handle_event("choose", _params, socket), do: {:noreply, socket}

  # LiveView has checked the size and the number of the files that were picked.
  def handle_event("attach", _params, socket) do
    %{entries: entries, max_entries: max} = upload = socket.assigns.uploads.files
    large = Enum.reject(entries, & &1.valid?)
    extra = Enum.drop(entries, max)

    error =
      cond do
        extra != [] ->
          "One message takes up to #{max} files."

        large != [] ->
          "#{hd(large).client_name} is larger than #{div(upload.max_file_size, 1_000_000)} MB."

        true ->
          nil
      end

    {:noreply, socket |> assign(attach_error: error) |> cancel_uploads(Enum.uniq(large ++ extra))}
  end

  def handle_event("cancel_upload", %{"ref" => ref}, socket) do
    entries = Enum.filter(socket.assigns.uploads.files.entries, &(&1.ref == ref))
    {:noreply, cancel_uploads(socket, entries)}
  end

  def handle_event("detach", %{"id" => id}, %{assigns: %{session: %{id: session_id}}} = socket) do
    if id = parse_id(id), do: Attachments.remove(session_id, id)
    {:noreply, assign(socket, pending: Attachments.pending(session_id), attach_error: nil)}
  end

  def handle_event("clear_choices", _params, %{assigns: %{session: %{id: id}}} = socket) do
    :ok = Sessions.clear_choices(id)
    {:noreply, socket}
  end

  defp preference_reply(socket, :ok), do: {:reply, %{ok: true}, socket}
  defp preference_reply(socket, {:error, reason}), do: {:reply, %{error: reason}, socket}

  @impl true
  def handle_async(list, result, socket) when list in [:models, :voices] do
    case result do
      {:ok, {:ok, items}} -> {:noreply, assign(socket, list, items)}
      {:ok, {:ok, items, _suggested_base}} -> {:noreply, assign(socket, list, items)}
      _error_or_exit -> {:noreply, update(socket, :failed, &[list | &1])}
    end
  end

  @impl true
  def handle_info(
        {:project_files_changed, id, kind},
        %{assigns: %{project: %{id: id} = p}} = socket
      ) do
    case kind do
      :notes -> {:noreply, assign(socket, notes: Projects.read_notes(p))}
      :memory -> {:noreply, assign(socket, memory: Projects.read_memory(p))}
    end
  end

  # Sent just before the conversation was closed.
  def handle_info({:state, _state}, %{assigns: %{session: nil}} = socket), do: {:noreply, socket}

  def handle_info({:state, state}, socket) when state in @orb_states do
    chat_open = state == :chatting or (state == :idle and socket.assigns.chat_open)

    # Once the answer was spoken, its row in the transcript takes over.
    saying = if state == :speaking, do: socket.assigns.saying, else: []

    socket =
      socket
      |> assign(orb_state: state, chat_open: chat_open, chat_progress: "", saying: saying)
      |> refresh_session()

    socket =
      if state in [:idle, :listening],
        do: assign(socket, telling: nil, replaying: nil),
        else: socket

    {:noreply, if(state == :idle, do: assign(socket, caption: nil), else: socket)}
  end

  def handle_info(
        {:text_delta, id, delta},
        %{assigns: %{session: %{id: id}, orb_state: :chatting}} = socket
      ) do
    {:noreply, update(socket, :chat_progress, &(&1 <> delta))}
  end

  def handle_info({:text_fallback, id}, %{assigns: %{session: %{id: id}}} = socket) do
    {:noreply, assign(socket, chat_open: true)}
  end

  # A search of the open session started, finished or left the list.
  def handle_info({:searches_changed, id}, %{assigns: %{session: %{id: id}}} = socket) do
    {:noreply, assign(socket, searches: searches(id))}
  end

  # A file was attached to the open session, removed or sent, here or in another tab.
  def handle_info({:attachments_changed, id}, %{assigns: %{session: %{id: id}}} = socket) do
    {:noreply, assign(socket, pending: Attachments.pending(id))}
  end

  # The answer to this search started being read out.
  def handle_info({:telling, search_id}, socket),
    do: {:noreply, assign(socket, telling: search_id)}

  # This saved answer is being said again.
  def handle_info({:replaying, message_id}, socket),
    do: {:noreply, assign(socket, replaying: message_id)}

  # The assistant's come one by one, a little before each is heard. The ones
  # said again have their line in Activity already.
  def handle_info({:caption, role, text, final?}, socket) do
    new? = role == :assistant and socket.assigns.replaying == nil
    saying = if new?, do: [text], else: []
    # The user's words are saved by now, with their files.
    socket = if role == :user and final?, do: refresh_session(socket), else: socket

    {:noreply,
     socket
     |> assign(caption: %{role: role, text: text})
     |> update(:saying, &(&1 ++ saying))}
  end

  def handle_info({:toast, text}, socket) do
    ref = make_ref()
    Process.send_after(self(), {:clear_toast, ref}, @toast_ms)
    {:noreply, socket |> assign(toast: %{text: text, ref: ref, on: true}) |> refresh_session()}
  end

  def handle_info({:clear_toast, ref}, %{assigns: %{toast: %{ref: ref} = toast}} = socket) do
    {:noreply, assign(socket, toast: %{toast | on: false})}
  end

  def handle_info({:workspace_changed}, socket), do: {:noreply, sync(socket)}

  def handle_info({:settings_changed}, socket), do: {:noreply, refresh_settings(socket)}

  def handle_info({:secrets_changed, name, source}, socket) do
    if source != self() and socket.assigns.live_action == :settings do
      send_update(IexcatWeb.SettingsComponent, id: "settings", refresh_key: name)
    end

    {:noreply, assign(socket, direction: direction(socket.assigns.talk))}
  end

  # Late messages from a project or session we just switched away from.
  def handle_info(_message, socket), do: {:noreply, socket}

  # `current` is the file now. When the assistant changed it while the field
  # was focused: blurring without typing shows its version; lines it appended
  # (save_memory) are kept after the user's text; any other change is kept
  # and the user's edit is not saved, with a note saying so.
  defp save_file(socket, kind, value, current, write) do
    seen = socket.assigns.seen[kind]
    socket = update(socket, :seen, &Map.delete(&1, kind))
    key = String.to_existing_atom(kind)

    cond do
      value == current ->
        assign(socket, key, current)

      value == seen ->
        socket |> assign(key, current) |> update(:files_rev, &(&1 + 1))

      seen == nil or current == seen ->
        :ok = write.(value)
        assign(socket, key, value)

      String.starts_with?(current, seen) ->
        added = current |> binary_part(byte_size(seen), byte_size(current) - byte_size(seen))
        merged = join_lines(value, String.trim_leading(added, "\n"))
        :ok = write.(merged)
        socket |> assign(key, merged) |> update(:files_rev, &(&1 + 1))

      true ->
        socket
        |> assign(key, current)
        |> update(:files_rev, &(&1 + 1))
        |> put_flash(
          :error,
          "The assistant changed the #{kind} while you were editing, so your edit wasn't saved."
        )
    end
  end

  ## The rail

  defp new_session(socket, project) do
    {:ok, session} = Sessions.create_session(project.id)
    socket |> assign(pane_tab: :notes) |> push_patch(to: ~p"/s/#{session.id}")
  end

  defp kind("session"), do: :session
  defp kind("project"), do: :project
  defp kind(_other), do: nil

  defp parse_id(id) do
    case Integer.parse(to_string(id)) do
      {id, ""} -> id
      _ -> nil
    end
  end

  # The session or project an event names, if it still exists.
  defp fetch(kind, id) do
    case {kind, parse_id(id)} do
      {_kind, nil} -> nil
      {:session, id} -> Sessions.get_session(id)
      {:project, id} -> Projects.get_project(id)
      _ -> nil
    end
  end

  defp name_of(:session, session), do: session.title
  defp name_of(:project, project), do: project.name

  # Only the item being renamed is saved: the blur that follows Enter or
  # Escape (as the field leaves the page) finds the rename over. An empty or
  # too long name keeps the old one.
  defp rename_in_place(socket, kind, id, name) do
    if socket.assigns.renaming == {kind, parse_id(id)} do
      name = String.trim(name || "")
      item = fetch(kind, id)

      if item && name not in ["", name_of(kind, item)] do
        case kind do
          :session -> Sessions.rename_session(item, name)
          :project -> Projects.rename_project(item, name)
        end
      end

      socket |> focus_renamed() |> assign(renaming: nil) |> sync()
    else
      socket
    end
  end

  # The rename field is leaving the page: names its item in the rail and in the
  # sheet, for the SidebarMenu hook to focus if the keyboard left the field.
  # Enter saves by the field's blur first, so both ways of saving send this.
  defp focus_renamed(%{assigns: %{renaming: {kind, id}}} = socket),
    do: push_event(socket, "focus_item", %{ids: ["#{kind}-#{id}", "sheet-#{kind}-#{id}"]})

  defp focus_renamed(socket), do: socket

  # After a create, rename, pin or delete, here or in another tab: reloads
  # the rail and the open session's title and project name. When the open
  # session is gone, opens another (reopen/2).
  defp sync(%{assigns: %{session: nil}} = socket),
    do: assign(socket, projects: Projects.list_projects(), recent: Sessions.recent_sessions())

  defp sync(%{assigns: %{session: current}} = socket) do
    projects = Projects.list_projects()
    socket = assign(socket, projects: projects)

    case Sessions.get_session(current.id) do
      nil ->
        reopen(socket, current.project_id)

      session ->
        assign(socket,
          session: session,
          project: Enum.find(projects, &(&1.id == session.project_id)),
          sessions: Sessions.list_sessions(session.project_id),
          page_title: session.title
        )
        |> refresh_talk()
    end
  end

  # The open session was deleted: open the first session of its project, or
  # of the first project when that project went too, creating one when it has
  # none. With no project left, the empty state. Settings stays open.
  defp reopen(socket, project_id) do
    projects = socket.assigns.projects
    project = Enum.find(projects, &(&1.id == project_id)) || List.first(projects)
    settings? = socket.assigns.live_action == :settings

    case project do
      nil when settings? ->
        close_session(socket)

      nil ->
        push_patch(socket, to: ~p"/")

      project ->
        {:ok, session} = Sessions.first_or_create_session(project.id)

        if settings?,
          do: open_session(socket, session),
          else: push_patch(socket, to: ~p"/s/#{session.id}")
    end
  end

  defp cancel_uploads(socket, entries),
    do: Enum.reduce(entries, socket, &cancel_upload(&2, :files, &1.ref))

  # The file is here: it waits with the session for its next message.
  defp uploaded(:files, %{done?: true} = entry, %{assigns: %{session: %{id: id}}} = socket) do
    result =
      consume_uploaded_entry(socket, entry, fn %{path: path} ->
        {:ok, Attachments.add(id, entry.client_name, File.read!(path))}
      end)

    case result do
      {:ok, _file} -> {:noreply, assign(socket, pending: Attachments.pending(id))}
      {:error, text} -> {:noreply, assign(socket, attach_error: text)}
    end
  end

  defp uploaded(:files, _entry, socket), do: {:noreply, socket}

  defp join_lines(text, ""), do: text

  defp join_lines(text, more),
    do:
      if(text == "" or String.ends_with?(text, "\n"),
        do: text <> more,
        else: text <> "\n" <> more
      )

  ## Loading

  defp refresh_shell(socket) do
    socket |> assign(projects: Projects.list_projects()) |> refresh_settings()
  end

  defp refresh_settings(socket) do
    settings = Settings.get()
    device = Settings.device(settings, socket.assigns.device_id)

    assign(socket,
      settings: settings,
      device: device,
      voice_settings: voice_settings(settings, device)
    )
    |> refresh_talk()
  end

  # What the open conversation runs on: Settings with its own choices. When
  # that changes where the menu's lists come from, they are loaded again.
  defp refresh_talk(%{assigns: %{session: session, settings: settings, talk: old}} = socket) do
    talk = if session, do: Settings.for_session(session), else: settings
    brain = Settings.brain(talk)
    socket = assign(socket, talk: talk, brain: brain, direction: direction(talk))

    if socket.assigns.models && list_sources(talk) != list_sources(old),
      do: load_menu(socket),
      else: socket
  end

  defp list_sources(talk),
    do: {Map.take(Settings.brain(talk), ~w(id format base_url)), talk["mouth"]["provider"]}

  # Catalog caches both lists, so opening the menu again is free.
  defp load_menu(%{assigns: %{talk: talk, brain: brain}} = socket) do
    socket =
      socket
      |> assign(models: [], voices: [], failed: [])
      |> start_async(:models, fn -> Catalog.brain_models(brain) end)

    if talk["mouth"]["provider"] == "elevenlabs",
      do: start_async(socket, :voices, &Catalog.elevenlabs_voices/0),
      else: socket
  end

  # The voice picked in the menu, as Sessions.choose/3 takes it.
  defp voice(%{assigns: %{talk: %{"mouth" => %{"provider" => "groq"}}}}, id),
    do: %{"groq_voice" => id}

  defp voice(%{assigns: %{voices: voices}}, id) do
    voice = Enum.find(voices || [], &(&1.id == id))
    voice && %{"voice_id" => id, "voice_name" => voice.name}
  end

  # The first setting a turn still needs, as a direction on the talk screen.
  defp direction(%{"ears" => ears, "mouth" => mouth} = settings) do
    brain = Settings.brain(settings)

    cond do
      Settings.keys(ears["provider"]) == [] ->
        "Add #{provider_key(ears["provider"])} key in Settings to start talking."

      (brain["base_url"] || "") == "" or (brain["model"] || "") == "" ->
        "Choose a Brain endpoint and model in Settings to start talking."

      Settings.keys(mouth["provider"]) == [] ->
        "Add #{provider_key(mouth["provider"])} key in Settings so replies can be spoken."

      true ->
        nil
    end
  end

  defp provider_key("groq"), do: "a Groq"
  defp provider_key("elevenlabs"), do: "an ElevenLabs"
  defp provider_key("cohere"), do: "a Cohere"

  # What the browser voice client (assets/js/voice_hook.js) reads from data-settings.
  defp voice_settings(settings, device) do
    turn = settings["turn"]

    JSON.encode!(%{
      sensitivity: turn["sensitivity"],
      wait_ms: turn["wait_ms"],
      interrupt_by_voice: turn["interrupt_by_voice"],
      playful: settings["look"]["playful"],
      shortcuts: settings["shortcuts"],
      microphone: device["microphone"],
      speaker: device["speaker"],
      echo_hint: device["echo_hint"]
    })
  end

  defp open_session(socket, session) do
    project = Projects.get_project!(session.project_id)
    switched? = socket.assigns.session == nil or socket.assigns.session.id != session.id

    socket
    |> subscribe(["project:#{project.id}", "session:#{session.id}"])
    |> assign(
      project: project,
      session: session,
      sessions: Sessions.list_sessions(project.id),
      recent: nil,
      notes: Projects.read_notes(project),
      memory: Projects.read_memory(project),
      transcript: Sessions.transcript(session.id),
      searches: searches(session.id),
      pending: Attachments.pending(session.id),
      page_title: session.title
    )
    |> refresh_talk()
    |> then(fn s ->
      if switched?,
        do:
          assign(s,
            orb_state: :idle,
            caption: nil,
            telling: nil,
            replaying: nil,
            saying: [],
            filter: :all,
            reading: nil,
            toast: nil,
            chat_open: false,
            chat_progress: "",
            attach_error: nil,
            renaming: nil
          )
          # They were meant for the other conversation.
          |> cancel_uploads(s.assigns.uploads.files.entries),
        else: s
    end)
  end

  defp close_session(socket) do
    socket
    |> subscribe([])
    |> assign(
      project: nil,
      session: nil,
      sessions: [],
      recent: Sessions.recent_sessions(),
      notes: "",
      memory: "",
      transcript: [],
      searches: [],
      pending: [],
      telling: nil,
      replaying: nil,
      saying: [],
      orb_state: :idle,
      caption: nil,
      chat_open: false,
      chat_progress: "",
      renaming: nil,
      page_title: nil
    )
  end

  # The session's searches that are running or waiting to be read out.
  defp searches(session_id) do
    for search <- Searches.visible(session_id) do
      search
      |> Map.take([:id, :query, :status, :error, :inserted_at, :finished_at])
      |> Map.merge(%{
        pages: Searches.pages(search.digest),
        answer: Searches.answer(search.digest),
        empty: Searches.empty?(search.digest)
      })
    end
  end

  # The browser's distance from UTC in minutes (assets/js/app.js), for the
  # times in Activity. It is today's: a time from the other side of a change to
  # or from summer time is an hour off.
  defp utc_offset(%{"utc_offset" => minutes}) when minutes in -1440..1440, do: minutes
  defp utc_offset(_params), do: 0

  # The session title (set from the first thing said), its place in the rail
  # and the transcript change as turns are saved. A session deleted in
  # another tab may still send a late event: sync/1 then opens another.
  defp refresh_session(%{assigns: %{session: %{id: id}}} = socket) do
    case Sessions.get_session(id) do
      nil ->
        sync(socket)

      session ->
        assign(socket,
          session: session,
          sessions: Sessions.list_sessions(session.project_id),
          transcript: Sessions.transcript(id),
          today: Activity.today(socket.assigns.utc_offset),
          page_title: session.title
        )
    end
  end

  defp refresh_session(socket), do: socket

  defp subscribe(socket, topics) do
    current = socket.assigns.topics

    if connected?(socket) and topics != current do
      Enum.each(current -- topics, &Phoenix.PubSub.unsubscribe(Iexcat.PubSub, &1))
      Enum.each(topics -- current, &Phoenix.PubSub.subscribe(Iexcat.PubSub, &1))
      assign(socket, topics: topics)
    else
      socket
    end
  end

  defp project_form(name \\ "", error \\ nil) do
    errors = if error, do: [name: {error, []}], else: []
    to_form(%{"name" => name}, as: :project, errors: errors)
  end

  ## Template helpers

  # The chat thread's messages: the last 20 said or typed. Tool and event
  # rows aren't shown, so they don't take a place among them.
  defp chat_messages(transcript),
    do: transcript |> Enum.filter(&(&1.role in ["assistant", "user"])) |> Enum.take(-20)

  defp provider_options(talk),
    do: for(id <- Settings.brain_ids(talk), do: {Settings.brain(talk, id)["label"], id})

  defp model_options(models, model) do
    label = if model in [nil, ""], do: "Choose a model", else: model
    (models || []) |> Enum.map(&{&1, &1}) |> with_current({label, model})
  end

  defp voice_options(%{"provider" => "groq"} = mouth, _voices) do
    mouth["groq_model"]
    |> Groq.voices()
    |> Enum.map(&{String.capitalize(&1), &1})
    |> with_current(voice_in_use(mouth))
  end

  defp voice_options(mouth, voices),
    do: (voices || []) |> Enum.map(&{&1.name, &1.id}) |> with_current(voice_in_use(mouth))

  defp voice_in_use(%{"provider" => "groq", "groq_voice" => voice}),
    do: {String.capitalize(voice), voice}

  defp voice_in_use(%{"voice_id" => id, "voice_name" => name}),
    do: {name || id || "Choose a voice", id}

  # The one in use stays in the list, loaded or not.
  defp with_current(options, {_label, value} = current),
    do: if(List.keymember?(options, value, 1), do: options, else: [current | options])

  # The voice in use, once its list is loaded, for its sample.
  defp sample(%{"provider" => "elevenlabs", "voice_id" => id}, voices),
    do: Enum.find_value(voices || [], &(&1.id == id && &1.preview_url))

  defp sample(_mouth, _voices), do: nil

  defp action_label(:idle), do: "Start voice mode"
  defp action_label(:chatting), do: "Stop reply"
  defp action_label(_state), do: "Stop voice mode"

  defp one_or_several([_]), do: "one"
  defp one_or_several(_searches), do: "several"

  defp searches_open?(searches, unfolded), do: one_or_several(searches) in unfolded

  defp state_label(:listening), do: "Listening"
  defp state_label(:thinking), do: "Thinking"
  defp state_label(:chatting), do: "Writing…"
  defp state_label(:speaking), do: "Speaking"
  defp state_label(:idle), do: "Tap to talk"
end
