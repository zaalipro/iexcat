defmodule IexcatWeb.WorkspaceComponents do
  @moduledoc """
  Pieces of the app shell: the project rail (laptop), the projects sheet and
  top bar (phone), their context menu and rename field, the
  Notes/Memory/Activity pane, the search bar under the caption,
  the new-project form and the mockup's line icons.

  Markup, class names and copy follow the approved mockups in
  `docs/ui/iexcat-ui-proposal.html`.
  """
  use IexcatWeb, :html

  alias Iexcat.Searches
  alias Phoenix.LiveView.JS

  @doc "Closes the phone sheets (projects, notes/memory, activity)."
  def close_sheets(js \\ %JS{}), do: JS.remove_class(js, "proj-open side-open", to: "#app")

  @doc "Opens the phone notes or activity sheet on `tab`."
  def open_side(tab) do
    JS.push("tab", value: %{tab: tab}) |> JS.add_class("side-open", to: "#app")
  end

  ## Rail (1024 px and wider)

  # Every project and session in the rail and the phone sheet carries
  # data-menu, data-id and data-pinned for the context menu (sidebar_menu/1);
  # projects also carry data-sessions for its delete warning. While
  # `renaming` is {:session | :project, id}, that item is a field instead.

  attr :projects, :list, required: true
  attr :project, :any, required: true
  attr :sessions, :list, required: true
  attr :session, :any, required: true
  attr :adding_project, :boolean, required: true
  attr :project_form, :any, required: true
  attr :renaming, :any, default: nil
  attr :rename_form, :any, default: nil

  def rail(assigns) do
    ~H"""
    <aside class="rail" id="rail" aria-label="Projects">
      <div class="brand">iexcat</div>
      <div class="rail-h">
        Projects
        <button
          class="plus"
          id="rail-new-project"
          phx-click="show_new_project"
          aria-label="New project"
          aria-expanded={to_string(@adding_project)}
        >
          <.glyph name="plus" />
        </button>
      </div>
      <.new_project_form
        :if={@adding_project}
        id="new-project-rail"
        form={@project_form}
        class="rail-form"
        focus
      />
      <nav class="projects">
        <%= for p <- @projects do %>
          <%= if @renaming == {:project, p.id} do %>
            <.rename_field
              id={"rename-project-#{p.id}"}
              event="rename_project"
              form={@rename_form}
              label="Project name"
              class="proj-rename"
            />
          <% else %>
            <button
              id={"project-#{p.id}"}
              class={["proj", open?(p, @project) && "open"]}
              phx-click="select_project"
              phx-value-id={p.id}
              aria-current={open?(p, @project) && "true"}
              data-menu="project"
              data-id={p.id}
              data-pinned={to_string(p.pinned_at != nil)}
              data-sessions={p.session_count}
              aria-keyshortcuts="Shift+F10"
            >
              {p.name}<.pin_mark :if={p.pinned_at} /><small>{sessions_label(p.session_count)}</small>
            </button>
          <% end %>
          <div :if={open?(p, @project)} class="sessions">
            <%= for s <- @sessions do %>
              <%= if @renaming == {:session, s.id} do %>
                <.rename_field
                  id={"rename-session-#{s.id}"}
                  event="rename_session"
                  form={@rename_form}
                  label="Session name"
                  class="sess-rename"
                />
              <% else %>
                <button
                  id={"session-#{s.id}"}
                  class={["sess", current?(s, @session) && "on"]}
                  phx-click="select_session"
                  phx-value-id={s.id}
                  aria-current={current?(s, @session) && "true"}
                  data-menu="session"
                  data-id={s.id}
                  data-pinned={to_string(s.pinned_at != nil)}
                  aria-keyshortcuts="Shift+F10"
                >
                  <i></i>{s.title}<.pin_mark :if={s.pinned_at} />
                </button>
              <% end %>
            <% end %>
            <button class="sess add" id="new-session" phx-click="new_session">
              <i></i>New session
            </button>
          </div>
        <% end %>
      </nav>
      <div class="rail-foot">
        <.link patch={~p"/settings"} id="rail-settings"><.glyph name="settings" />Settings</.link>
      </div>
    </aside>
    """
  end

  ## Phone top bar and projects sheet (below 1024 px)

  attr :project, :any, required: true
  attr :session, :any, required: true
  attr :title_rev, :integer, default: 0

  def phone_top(assigns) do
    ~H"""
    <header class="p-top">
      <div class="p-title">
        <button
          class="proj-btn"
          id="project-menu"
          aria-haspopup="dialog"
          phx-click={JS.add_class("proj-open", to: "#app")}
        >
          {if @project, do: @project.name, else: "iexcat"}
          <.glyph name="chevron" />
        </button>
        <form :if={@session} id="rename-session-phone" phx-submit="rename_session">
          <input
            id="session-title-phone"
            class="sess-name"
            name="title"
            value={@session.title}
            data-rev={@title_rev}
            phx-blur="rename_session"
            aria-label="Session title"
            autocomplete="off"
            maxlength="200"
          />
        </form>
      </div>
      <div :if={@session} class="p-icons">
        <button
          class="icon-btn"
          id="open-notes"
          aria-label="Open project notes"
          phx-click={open_side("notes")}
        >
          <.glyph name="notes" />
        </button>
        <button
          class="icon-btn"
          id="open-transcript"
          aria-label="Open activity"
          phx-click={open_side("transcript")}
        >
          <.glyph name="transcript" />
        </button>
      </div>
    </header>
    """
  end

  attr :projects, :list, required: true
  attr :project, :any, required: true
  attr :sessions, :list, required: true
  attr :session, :any, required: true
  attr :adding_project, :boolean, required: true
  attr :project_form, :any, required: true
  attr :renaming, :any, default: nil
  attr :rename_form, :any, default: nil

  # A long press on a project or session opens the same context menu as a
  # right-click on the rail.
  def project_sheet(assigns) do
    ~H"""
    <div class="proj-sheet" id="proj-sheet" role="dialog" aria-label="Projects and sessions">
      <div class="grab"></div>
      <div class="sheet-body">
        <.new_project_form
          :if={@adding_project}
          id="new-project-sheet"
          form={@project_form}
          class="sheet-form"
          button="Create"
          focus
        />
        <div :for={p <- @projects} class="group">
          <%= cond do %>
            <% @renaming == {:project, p.id} -> %>
              <.rename_field
                id={"sheet-rename-project-#{p.id}"}
                event="rename_project"
                form={@rename_form}
                label="Project name"
                class="g-rename"
              />
            <% open?(p, @project) -> %>
              <div
                class="g-head"
                id={"sheet-project-#{p.id}"}
                data-menu="project"
                data-id={p.id}
                data-pinned={to_string(p.pinned_at != nil)}
                data-sessions={p.session_count}
              >
                {p.name}
                <span><.pin_mark :if={p.pinned_at} />{sessions_label(p.session_count)}</span>
              </div>
            <% true -> %>
              <button
                class="g-head"
                id={"sheet-project-#{p.id}"}
                phx-click={JS.push("select_project", value: %{id: p.id}) |> close_sheets()}
                data-menu="project"
                data-id={p.id}
                data-pinned={to_string(p.pinned_at != nil)}
                data-sessions={p.session_count}
                aria-keyshortcuts="Shift+F10"
              >
                {p.name}
                <span><.pin_mark :if={p.pinned_at} />{sessions_label(p.session_count)}</span>
              </button>
          <% end %>
          <%= if open?(p, @project) do %>
            <%= for s <- @sessions do %>
              <%= if @renaming == {:session, s.id} do %>
                <.rename_field
                  id={"sheet-rename-session-#{s.id}"}
                  event="rename_session"
                  form={@rename_form}
                  label="Session name"
                  class="row-rename"
                />
              <% else %>
                <button
                  id={"sheet-session-#{s.id}"}
                  class={["row", current?(s, @session) && "now"]}
                  phx-click={JS.push("select_session", value: %{id: s.id}) |> close_sheets()}
                  data-menu="session"
                  data-id={s.id}
                  data-pinned={to_string(s.pinned_at != nil)}
                  aria-keyshortcuts="Shift+F10"
                >
                  {s.title}
                  <span><.pin_mark :if={s.pinned_at} />{when_label(s, @session)}</span>
                </button>
              <% end %>
            <% end %>
            <button
              class="row add"
              id="sheet-new-session"
              phx-click={JS.push("new_session") |> close_sheets()}
            >
              New session
            </button>
          <% end %>
        </div>
      </div>
      <div class="sheet-foot">
        <button id="sheet-new-project" phx-click="show_new_project">New project</button>
        <button id="sheet-settings" phx-click={close_sheets() |> JS.patch(~p"/settings")}>
          Settings
        </button>
      </div>
    </div>
    """
  end

  ## Notes / Memory / Activity pane (a sheet on phones)

  attr :tab, :atom, required: true
  attr :notes, :string, required: true
  attr :memory, :string, required: true
  attr :transcript, :list, required: true
  attr :searches, :list, required: true
  attr :telling, :any, required: true
  attr :session, :any, required: true
  attr :files_rev, :integer, default: 0

  def side_pane(assigns) do
    ~H"""
    <aside class="side" id="side" data-tab={@tab} aria-label="Notes, memory and activity">
      <div class="sheet-top">
        <%= if @tab == :transcript do %>
          <button class="back" id="close-side" phx-click={close_sheets()}>
            <.glyph name="back" />Back to talking
          </button>
          <b>Activity</b>
        <% else %>
          <button class="txt-btn" id="close-side" phx-click={close_sheets()}>Close</button>
          <b>Notes</b>
          <span></span>
        <% end %>
      </div>
      <div class="tabs" role="tablist">
        <button
          :for={{tab, label} <- [notes: "Notes", memory: "Memory", transcript: "Activity"]}
          id={"tab-#{tab}"}
          class={"t-#{tab}"}
          role="tab"
          aria-pressed={to_string(@tab == tab)}
          aria-selected={to_string(@tab == tab)}
          phx-click="tab"
          phx-value-tab={tab}
        >
          {label}
        </button>
      </div>
      <div class="pane" id="p-notes" hidden={@tab != :notes}>
        <div class="path">AGENTS.md, saves when you click away</div>
        <textarea
          id="notes"
          phx-hook="LiveFile"
          phx-focus="focus_notes"
          phx-blur="save_notes"
          data-rev={@files_rev}
          aria-label="Project notes"
          spellcheck="false"
        >{Phoenix.HTML.Form.normalize_value("textarea", @notes)}</textarea>
      </div>
      <div class="pane" id="p-memory" hidden={@tab != :memory}>
        <div class="path">MEMORY.md, written by the assistant. You can edit it too.</div>
        <textarea
          id="memory"
          phx-hook="LiveFile"
          phx-focus="focus_memory"
          phx-blur="save_memory"
          data-rev={@files_rev}
          aria-label="Project memory"
          spellcheck="false"
        >{Phoenix.HTML.Form.normalize_value("textarea", @memory)}</textarea>
      </div>
      <div class="pane" id="p-transcript" hidden={@tab != :transcript}>
        <.searches searches={@searches} telling={@telling} />
        <div class="log">
          <div id="transcript">
            <h3 class="tr-title">{@session.title}</h3>
            <p :if={@transcript == []} class="msg quiet">Nothing said yet.</p>
            <%= for row <- transcript_rows(@transcript, @session.summary) do %>
              <%= case row do %>
                <% :summary -> %>
                  <div class="msg summary-marker">
                    <small>Earlier turns were summarized to save space</small>
                  </div>
                <% {:note, id, icon, text} -> %>
                  <div class="msg note" id={"msg-#{id}"}>
                    <.icon name={icon} class="size-4" />{text}
                  </div>
                <% {:msg, m} -> %>
                  <div class={["msg", m.role == "user" && "you"]} id={"msg-#{m.id}"}>
                    <small>{if m.role == "user", do: "You", else: "Assistant"}</small>{m.content}
                  </div>
              <% end %>
            <% end %>
          </div>
        </div>
      </div>
    </aside>
    """
  end

  @doc """
  Transcript rows in order: compacted messages, then the summary marker (when
  the session was compacted), then the active ones. Tool results become a
  short note with an icon, and so do web searches: the ones a call started or
  found running, and each result (an `event` row, whose text isn't shown).
  Other search rows are left out, and so are empty messages.
  """
  def transcript_rows(messages, summary) do
    {compacted, active} = Enum.split_while(messages, & &1.compacted)
    marker = if summary not in [nil, ""] and compacted != [], do: [:summary], else: []
    Enum.flat_map(compacted, &row/1) ++ marker ++ Enum.flat_map(active, &row/1)
  end

  # Labelled by the row's result (Iexcat.Voice.Tools.run/3): a refused call,
  # or one with bad arguments, saved nothing.
  defp row(%{role: "tool", tool_name: "save_memory", content: "Saved to memory.", id: id}),
    do: [{:note, id, "hero-bookmark", "Saved to memory"}]

  defp row(%{role: "tool", tool_name: "save_memory", id: id}),
    do: [{:note, id, "hero-bookmark", "Memory not saved"}]

  defp row(%{role: "tool", tool_name: "update_notes", content: "Notes updated.", id: id}),
    do: [{:note, id, "hero-pencil", "Notes updated"}]

  defp row(%{role: "tool", tool_name: "update_notes", id: id}),
    do: [{:note, id, "hero-pencil", "Notes not updated"}]

  defp row(%{
         role: "tool",
         tool_name: "web_search",
         tool_args: %{"_searching" => [_ | _] = queries},
         id: id
       }),
       do: [
         {:note, id, "hero-magnifying-glass", "Searching the web: #{Enum.join(queries, "; ")}"}
       ]

  defp row(%{role: "tool"}), do: []

  defp row(%{role: "event", tool_args: args, id: id}) do
    label = if args["failed"] == true, do: "Search failed: ", else: "Search result: "
    [{:note, id, "hero-magnifying-glass", label <> Searches.clean_query(args["query"])}]
  end

  defp row(%{content: content} = m) do
    if is_binary(content) and String.trim(content) != "", do: [{:msg, m}], else: []
  end

  ## Web searches: the bar under the caption and the list in Activity

  @search_words %{
    "running" => "Searching",
    "ready" => "Ready",
    "failed" => "Failed",
    "lost" => "Failed"
  }

  attr :searches, :list, required: true, doc: "maps of `:id`, `:query` and `:status`"
  attr :telling, :any, required: true, doc: "the id of the search being read out, or nil"
  attr :voice_off, :boolean, required: true

  @doc """
  The searches that are running or waiting to be read out
  (`Iexcat.Searches.visible/1`), as one segment each and one line of text. A
  click opens Activity, which lists them.
  """
  def search_bar(assigns) do
    {text, more} = search_line(assigns.searches, assigns.telling, assigns.voice_off)
    assigns = assign(assigns, text: text, more: more)

    ~H"""
    <button
      type="button"
      id="search-bar"
      class="search-bar"
      phx-click={JS.push("show_activity") |> JS.add_class("side-open", to: "#app")}
      title="Show searches in Activity"
    >
      <span class="segs">
        <span
          :for={s <- @searches}
          id={"seg-#{s.id}"}
          class={["search-seg", "is-#{s.status}", s.id == @telling && "is-telling"]}
          phx-remove={JS.transition("is-gone", time: 250)}
        ></span>
      </span>
      <span id="search-line" class="search-line">
        <span>{@text}</span>
        <span :if={@more}>{" · " <> @more}</span>
      </span>
    </button>
    """
  end

  # The line's text and what follows it, which a long query doesn't push out.
  defp search_line(searches, telling, voice_off) do
    {told, rest} = Enum.split_with(searches, &(&1.id == telling))
    ready = Enum.count(rest, &(&1.status == "ready"))

    hint =
      if voice_off and ready > 0,
        do: "turn on voice to hear #{if ready == 1, do: "it", else: "them"}"

    case {told, rest} do
      {[one], []} -> {one.query, nil}
      {[one], _} -> {one.query, search_counts(rest, ~w(Ready Searching Failed))}
      {[], [one]} -> {"#{@search_words[one.status]}: #{one.query}", hint}
      {[], _} -> {search_counts(rest, ~w(Searching Ready Failed)), hint}
    end
  end

  defp search_counts(searches, words) do
    counts = Enum.frequencies_by(searches, &@search_words[&1.status])
    for(w <- words, n = counts[w], do: "#{n} #{String.downcase(w)}") |> Enum.join(", ")
  end

  # The Voice hook sends Tell me now and × to the session over the voice
  # channel, by the item's data-id. On a phone, Tell me now goes back to the
  # conversation, where the answer or a refusal shows. The list stays on the
  # page while it is empty: adding it would scroll the log below it back down.
  defp searches(assigns) do
    ~H"""
    <ul id="searches" class="searches" role="list" aria-label="Web searches">
      <li
        :for={s <- @searches}
        id={"search-#{s.id}"}
        class={["search", s.id == @telling && "is-telling"]}
        data-id={s.id}
      >
        <span class="search-query" title={s.query}>{s.query}</span>
        <span class="search-state">
          {if s.id == @telling, do: "Telling you", else: search_word(s.status)}
        </span>
        <button
          :if={s.status != "running" and s.id != @telling}
          type="button"
          class="search-read"
          data-read
          phx-click={close_sheets()}
          aria-label={"Tell me now: #{s.query}"}
        >
          Tell me now
        </button>
        <button type="button" class="search-x" data-cancel aria-label={"Remove: #{s.query}"}>
          <.icon name="hero-x-mark" class="size-4" />
        </button>
      </li>
    </ul>
    """
  end

  defp search_word(status), do: @search_words[status]

  ## New project form

  attr :id, :string, required: true
  attr :form, :any, required: true
  attr :class, :string, default: "np-form"
  attr :button, :string, default: nil
  attr :focus, :boolean, default: false

  def new_project_form(assigns) do
    ~H"""
    <.form for={@form} id={@id} phx-submit="new_project" class={@class}>
      <div class="np-row">
        <input
          type="text"
          id={"#{@id}-name"}
          name={@form[:name].name}
          value={@form[:name].value}
          class="field"
          placeholder="Project name"
          aria-label="Project name"
          autocomplete="off"
          maxlength="200"
          required
          phx-mounted={@focus && JS.focus()}
        />
        <button :if={@button} type="submit" class="primary">{@button}</button>
      </div>
      <p :for={{msg, _} <- @form[:name].errors} class="form-error" role="alert">{msg}</p>
    </.form>
    """
  end

  ## Rename in place, pins and the context menu

  attr :id, :string, required: true
  attr :event, :string, required: true, doc: "rename_session or rename_project"
  attr :form, :any, required: true, doc: "id and name of the item"
  attr :label, :string, required: true
  attr :class, :string, default: nil

  @doc """
  A rail or sheet name as a field. Enter or blur saves, Escape cancels, and
  an empty name keeps the old one (AppLive). The text is selected on focus
  (the `SidebarMenu` hook, through `data-rename`).
  """
  def rename_field(assigns) do
    ~H"""
    <%!-- The id goes as a phx-value: a control named "id" would shadow the
    form's own id, and the patch then couldn't take the field off the page. --%>
    <.form
      for={@form}
      id={@id}
      class={["rename", @class]}
      phx-submit={@event}
      phx-value-id={@form[:id].value}
    >
      <.input
        field={@form[:name]}
        id={"#{@id}-input"}
        class="rename-input"
        aria-label={@label}
        autocomplete="off"
        maxlength="200"
        data-rename
        phx-mounted={JS.focus()}
        phx-blur={@event}
        phx-value-id={@form[:id].value}
        phx-keydown="cancel_rename"
        phx-key="Escape"
      />
    </.form>
    """
  end

  defp pin_mark(assigns) do
    ~H"""
    <.icon name="hero-pin" class="pin-mark" /><span class="sr-only">(pinned)</span>
    """
  end

  @doc """
  The context menu of the projects and sessions in the rail and the phone
  sheet, rendered once. The `SidebarMenu` hook (assets/js/sidebar_menu.js)
  owns it: it opens on a right-click or a long press on a `data-menu` item,
  shows the items for that kind, labels Pin or Unpin and pushes the chosen
  action. Delete asks for a second click first.
  """
  def sidebar_menu(assigns) do
    ~H"""
    <div
      id="sidebar-menu"
      class="ctx-menu"
      role="menu"
      aria-label="Actions"
      phx-hook="SidebarMenu"
      phx-update="ignore"
    >
      <button type="button" role="menuitem" tabindex="-1" id="menu-rename" data-action="rename">
        <.icon name="hero-pencil" class="size-4 ctx-icon" /><span>Rename</span>
      </button>
      <button type="button" role="menuitem" tabindex="-1" id="menu-pin" data-action="pin">
        <.icon name="hero-pin" class="size-4 ctx-icon" /><span data-label>Pin</span>
      </button>
      <button
        type="button"
        role="menuitem"
        tabindex="-1"
        id="menu-new-session"
        data-action="new_session"
        data-kind="project"
      >
        <.icon name="hero-plus" class="size-4 ctx-icon" /><span>New session</span>
      </button>
      <div class="ctx-sep" role="separator"></div>
      <button
        type="button"
        role="menuitem"
        tabindex="-1"
        id="menu-delete"
        class="danger"
        data-action="delete"
      >
        <.icon name="hero-trash" class="size-4 ctx-icon" />
        <span><span data-label>Delete</span><small data-hint hidden></small></span>
      </button>
      <%!-- Not a form field: iOS raises the keyboard only for a focus made during
           the tap, so on touch Rename focuses this until the name field appears. --%>
      <input
        id="menu-keyboard"
        class="ctx-keyboard"
        type="text"
        tabindex="-1"
        aria-hidden="true"
        autocomplete="off"
      />
    </div>
    """
  end

  ## Small helpers

  defp open?(project, current), do: current != nil and project.id == current.id
  defp current?(session, current), do: current != nil and session.id == current.id

  defp sessions_label(1), do: "1 session"
  defp sessions_label(n), do: "#{n} sessions"

  defp when_label(session, current) do
    if current?(session, current) do
      "now"
    else
      today = Date.utc_today()
      date = DateTime.to_date(session.updated_at)

      cond do
        date == today -> "Today"
        Date.diff(today, date) < 7 -> Calendar.strftime(date, "%a")
        true -> "#{Calendar.strftime(date, "%b")} #{date.day}"
      end
    end
  end

  ## Icons, drawn as in the mockups

  attr :name, :string, required: true

  def glyph(%{name: "plus"} = assigns) do
    ~H"""
    <svg
      viewBox="0 0 12 12"
      fill="none"
      stroke="currentColor"
      stroke-width="1.6"
      stroke-linecap="round"
      aria-hidden="true"
    ><path d="M6 1.5v9M1.5 6h9" /></svg>
    """
  end

  def glyph(%{name: "settings"} = assigns) do
    ~H"""
    <svg
      viewBox="0 0 24 24"
      fill="none"
      stroke="currentColor"
      stroke-width="1.7"
      stroke-linecap="round"
      aria-hidden="true"
    ><path d="M4 7h10M18 7h2M4 17h4M12 17h8" /><circle cx="16" cy="7" r="2" /><circle
      cx="10"
      cy="17"
      r="2"
    /></svg>
    """
  end

  def glyph(%{name: "pane"} = assigns) do
    ~H"""
    <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.7" aria-hidden="true"><rect
      x="3"
      y="4"
      width="18"
      height="16"
      rx="2.5"
    /><path d="M15 4v16" /></svg>
    """
  end

  def glyph(%{name: "mic"} = assigns) do
    ~H"""
    <svg
      viewBox="0 0 24 24"
      fill="none"
      stroke="currentColor"
      stroke-width="1.7"
      stroke-linecap="round"
      stroke-linejoin="round"
      aria-hidden="true"
    ><rect x="9" y="3" width="6" height="11" rx="3" /><path d="M5 11a7 7 0 0 0 14 0M12 18v3" /></svg>
    """
  end

  def glyph(%{name: "stop"} = assigns) do
    ~H"""
    <svg viewBox="0 0 24 24" fill="currentColor" aria-hidden="true"><rect
      x="7"
      y="7"
      width="10"
      height="10"
      rx="2.5"
    /></svg>
    """
  end

  def glyph(%{name: "back"} = assigns) do
    ~H"""
    <svg
      viewBox="0 0 16 16"
      fill="none"
      stroke="currentColor"
      stroke-width="1.8"
      stroke-linecap="round"
      aria-hidden="true"
    ><path d="M10 3L5 8l5 5" /></svg>
    """
  end

  def glyph(%{name: "chevron"} = assigns) do
    ~H"""
    <svg
      viewBox="0 0 16 16"
      fill="none"
      stroke="currentColor"
      stroke-width="1.8"
      stroke-linecap="round"
      stroke-linejoin="round"
      aria-hidden="true"
    ><path d="M4 6l4 4 4-4" /></svg>
    """
  end

  def glyph(%{name: "notes"} = assigns) do
    ~H"""
    <svg
      viewBox="0 0 24 24"
      fill="none"
      stroke="currentColor"
      stroke-width="1.7"
      stroke-linecap="round"
      stroke-linejoin="round"
      aria-hidden="true"
    ><path d="M14 3H7a2 2 0 0 0-2 2v14a2 2 0 0 0 2 2h10a2 2 0 0 0 2-2V8z" /><path d="M14 3v5h5M9 13h6M9 17h4" /></svg>
    """
  end

  def glyph(%{name: "transcript"} = assigns) do
    ~H"""
    <svg
      viewBox="0 0 24 24"
      fill="none"
      stroke="currentColor"
      stroke-width="1.7"
      stroke-linecap="round"
      aria-hidden="true"
    ><path d="M4 6h16M4 11h16M4 16h10" /></svg>
    """
  end
end
