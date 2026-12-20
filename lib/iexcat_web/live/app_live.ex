defmodule IexcatWeb.AppLive do
  @moduledoc """
  The app shell. One LiveView renders both layouts from the same assigns and
  CSS picks one: the workspace at 1024 px and wider (rail | orb | Notes,
  Memory and Transcript pane) and talk first below that (top bar, bottom
  sheets and the pill).

  It follows `"project:<id>"` to refresh notes and memory when the files
  change, and `"session:<id>"` for the orb state, captions and toasts sent by
  the live session process. The voice client (`phx-hook="Voice"`) is attached
  in the browser with `data-token` (a `"voice"` `Phoenix.Token`),
  `data-session-id` and `data-settings` on `#talk`.
  """
  use IexcatWeb, :live_view

  import IexcatWeb.WorkspaceComponents

  alias Iexcat.{Auth, Projects, Sessions, Settings}

  @tabs %{"notes" => :notes, "memory" => :memory, "transcript" => :transcript}
  @orb_states [:idle, :listening, :thinking, :speaking, :chatting]
  @toast_ms 2_600

  @impl true
  def mount(_params, session, socket) do
    if connected?(socket), do: Phoenix.PubSub.subscribe(Iexcat.PubSub, "settings")

    {:ok,
     assign(socket,
       device_id: Map.fetch!(session, "device_id"),
       projects: [],
       project: nil,
       sessions: [],
       session: nil,
       notes: "",
       memory: "",
       transcript: [],
       pane_tab: :notes,
       orb_state: :idle,
       caption: nil,
       chat_open: false,
       chat_progress: "",
       chat_form: to_form(%{"text" => ""}, as: :chat),
       toast: nil,
       voice_token: Phoenix.Token.sign(IexcatWeb.Endpoint, "voice", %{gen: Auth.generation()}),
       voice_settings: "{}",
       direction: nil,
       adding_project: false,
       project_form: project_form(),
       topics: [],
       seen: %{},
       files_rev: 0,
       title_rev: 0,
       host: host(socket.host_uri)
     )}
  end

  # The server address shown read-only in Settings → Access.
  defp host(%URI{host: host, port: port}) when port in [nil, 80, 443], do: host
  defp host(%URI{host: host, port: port}), do: "#{host}:#{port}"
  defp host(_not_mounted_at_router), do: nil

  @impl true
  def handle_params(%{"session_id" => id}, _uri, socket) do
    {:noreply, socket |> refresh_shell() |> open_session(Sessions.get_session!(id))}
  end

  def handle_params(_params, _uri, %{assigns: %{live_action: :index}} = socket) do
    case Sessions.latest_session() do
      nil -> {:noreply, socket |> refresh_shell() |> close_session()}
      latest -> {:noreply, push_navigate(socket, to: ~p"/s/#{latest.id}", replace: true)}
    end
  end

  def handle_params(_params, _uri, %{assigns: %{live_action: :settings}} = socket) do
    socket = refresh_shell(socket)

    socket =
      case {socket.assigns.session, Sessions.latest_session()} do
        {nil, nil} -> close_session(socket)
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

  def handle_event("new_session", _params, %{assigns: %{project: %{} = project}} = socket) do
    {:ok, session} = Sessions.create_session(project.id)
    {:noreply, socket |> assign(pane_tab: :notes) |> push_patch(to: ~p"/s/#{session.id}")}
  end

  def handle_event("select_session", %{"id" => id}, socket) do
    # As in the mockup, switching to another session shows its transcript.
    {:noreply, socket |> assign(pane_tab: :transcript) |> push_patch(to: ~p"/s/#{id}")}
  end

  def handle_event("select_project", %{"id" => id}, socket) do
    project = Projects.get_project!(id)

    session =
      case Sessions.list_sessions(project.id) do
        [latest | _] ->
          latest

        [] ->
          {:ok, session} = Sessions.create_session(project.id)
          session
      end

    {:noreply, push_patch(socket, to: ~p"/s/#{session.id}")}
  end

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
    {:noreply, assign(socket, pane_tab: Map.fetch!(@tabs, tab))}
  end

  def handle_event("toggle_panel", %{"panel" => panel}, socket) when panel in ~w(rail side) do
    :ok = Settings.toggle_panel(panel)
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

  defp preference_reply(socket, :ok), do: {:reply, %{ok: true}, socket}
  defp preference_reply(socket, {:error, reason}), do: {:reply, %{error: reason}, socket}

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

  def handle_info({:state, state}, socket) when state in @orb_states do
    chat_open = state == :chatting or (state == :idle and socket.assigns.chat_open)

    socket =
      socket
      |> assign(orb_state: state, chat_open: chat_open, chat_progress: "")
      |> refresh_session()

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

  def handle_info({:caption, role, text, _final?}, socket) do
    {:noreply, assign(socket, caption: %{role: role, text: text})}
  end

  def handle_info({:toast, text}, socket) do
    ref = make_ref()
    Process.send_after(self(), {:clear_toast, ref}, @toast_ms)
    {:noreply, socket |> assign(toast: %{text: text, ref: ref, on: true}) |> refresh_session()}
  end

  def handle_info({:clear_toast, ref}, %{assigns: %{toast: %{ref: ref} = toast}} = socket) do
    {:noreply, assign(socket, toast: %{toast | on: false})}
  end

  def handle_info({:settings_changed}, socket), do: {:noreply, refresh_settings(socket)}

  def handle_info({:secrets_changed, name, source}, socket) do
    if source != self() and socket.assigns.live_action == :settings do
      send_update(IexcatWeb.SettingsComponent, id: "settings", refresh_key: name)
    end

    {:noreply, assign(socket, direction: direction(socket.assigns.settings))}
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
      direction: direction(settings),
      voice_settings: voice_settings(settings, device)
    )
  end

  # The first setting a turn still needs, as a direction on the talk screen.
  defp direction(%{"ears" => ears, "brain" => brain, "mouth" => mouth}) do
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
      notes: Projects.read_notes(project),
      memory: Projects.read_memory(project),
      transcript: Sessions.transcript(session.id),
      page_title: session.title
    )
    |> then(fn s ->
      if switched?,
        do: assign(s, orb_state: :idle, caption: nil, toast: nil, chat_open: false),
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
      notes: "",
      memory: "",
      transcript: [],
      orb_state: :idle,
      caption: nil,
      page_title: nil
    )
  end

  # The session title (set from the first thing said), its place in the rail
  # and the transcript change as turns are saved.
  defp refresh_session(%{assigns: %{session: %{id: id}}} = socket) do
    session = Sessions.get_session!(id)

    assign(socket,
      session: session,
      sessions: Sessions.list_sessions(session.project_id),
      transcript: Sessions.transcript(id),
      page_title: session.title
    )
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

  defp action_label(:idle), do: "Start voice mode"
  defp action_label(:chatting), do: "Stop reply"
  defp action_label(_state), do: "Stop voice mode"

  defp state_label(:listening), do: "Listening"
  defp state_label(:thinking), do: "Thinking"
  defp state_label(:chatting), do: "Writing…"
  defp state_label(:speaking), do: "Speaking"
  defp state_label(:idle), do: "Tap to talk"
end
