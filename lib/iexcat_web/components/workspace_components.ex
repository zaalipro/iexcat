defmodule IexcatWeb.WorkspaceComponents do
  @moduledoc """
  Pieces of the app shell: the project rail (laptop), the projects sheet and
  top bar (phone), the Notes/Memory/Transcript pane, the new-project form and
  the mockup's line icons.

  Markup, class names and copy follow the approved mockups in
  `docs/ui/iexcat-ui-proposal.html`.
  """
  use IexcatWeb, :html

  alias Phoenix.LiveView.JS

  @doc "Closes the phone sheets (projects, notes/memory, transcript)."
  def close_sheets(js \\ %JS{}), do: JS.remove_class(js, "proj-open side-open", to: "#app")

  @doc "Opens the phone notes or transcript sheet on `tab`."
  def open_side(tab) do
    JS.push("tab", value: %{tab: tab}) |> JS.add_class("side-open", to: "#app")
  end

  ## Rail (1024 px and wider)

  attr :projects, :list, required: true
  attr :project, :any, required: true
  attr :sessions, :list, required: true
  attr :session, :any, required: true
  attr :adding_project, :boolean, required: true
  attr :project_form, :any, required: true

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
          <button
            id={"project-#{p.id}"}
            class={["proj", open?(p, @project) && "open"]}
            phx-click="select_project"
            phx-value-id={p.id}
            aria-current={open?(p, @project) && "true"}
          >
            {p.name}<small>{sessions_label(p.session_count)}</small>
          </button>
          <div :if={open?(p, @project)} class="sessions">
            <button
              :for={s <- @sessions}
              id={"session-#{s.id}"}
              class={["sess", current?(s, @session) && "on"]}
              phx-click="select_session"
              phx-value-id={s.id}
              aria-current={current?(s, @session) && "true"}
            >
              <i></i>{s.title}
            </button>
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
          aria-label="Open transcript"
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
          <%= if open?(p, @project) do %>
            <div class="g-head">{p.name} <span>{sessions_label(p.session_count)}</span></div>
            <button
              :for={s <- @sessions}
              id={"sheet-session-#{s.id}"}
              class={["row", current?(s, @session) && "now"]}
              phx-click={JS.push("select_session", value: %{id: s.id}) |> close_sheets()}
            >
              {s.title} <span>{when_label(s, @session)}</span>
            </button>
            <button
              class="row add"
              id="sheet-new-session"
              phx-click={JS.push("new_session") |> close_sheets()}
            >
              New session
            </button>
          <% else %>
            <button
              class="g-head"
              id={"sheet-project-#{p.id}"}
              phx-click={JS.push("select_project", value: %{id: p.id}) |> close_sheets()}
            >
              {p.name} <span>{sessions_label(p.session_count)}</span>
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

  ## Notes / Memory / Transcript pane (a sheet on phones)

  attr :tab, :atom, required: true
  attr :notes, :string, required: true
  attr :memory, :string, required: true
  attr :transcript, :list, required: true
  attr :session, :any, required: true
  attr :files_rev, :integer, default: 0

  def side_pane(assigns) do
    ~H"""
    <aside class="side" id="side" data-tab={@tab} aria-label="Notes, memory and transcript">
      <div class="sheet-top">
        <%= if @tab == :transcript do %>
          <button class="back" id="close-side" phx-click={close_sheets()}>
            <.glyph name="back" />Back to talking
          </button>
        <% else %>
          <button class="txt-btn" id="close-side" phx-click={close_sheets()}>Close</button>
          <b>Notes</b>
          <span></span>
        <% end %>
      </div>
      <div class="tabs" role="tablist">
        <button
          :for={{tab, label} <- [notes: "Notes", memory: "Memory", transcript: "Transcript"]}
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
        <div id="transcript">
          <h3 class="tr-title">{@session.title}</h3>
          <p :if={@transcript == []} class="msg quiet">Nothing said yet.</p>
          <%= for row <- transcript_rows(@transcript, @session.summary) do %>
            <%= case row do %>
              <% :summary -> %>
                <div class="msg summary-marker">
                  <small>Earlier turns were summarized to save space</small>
                </div>
              <% {:note, id, text} -> %>
                <div class="msg note" id={"msg-#{id}"}>{text}</div>
              <% {:msg, m} -> %>
                <div class={["msg", m.role == "user" && "you"]} id={"msg-#{m.id}"}>
                  <small>{if m.role == "user", do: "You", else: "Assistant"}</small>{m.content}
                </div>
            <% end %>
          <% end %>
        </div>
      </div>
    </aside>
    """
  end

  @doc """
  Transcript rows in order: compacted messages, then the summary marker (when
  the session was compacted), then the active ones. Tool results become a
  short note; empty messages are left out.
  """
  def transcript_rows(messages, summary) do
    {compacted, active} = Enum.split_while(messages, & &1.compacted)
    marker = if summary not in [nil, ""] and compacted != [], do: [:summary], else: []
    Enum.flat_map(compacted, &row/1) ++ marker ++ Enum.flat_map(active, &row/1)
  end

  defp row(%{role: "tool", tool_name: "save_memory", id: id}),
    do: [{:note, id, "Saved to memory"}]

  defp row(%{role: "tool", tool_name: "update_notes", id: id}), do: [{:note, id, "Notes updated"}]
  defp row(%{role: "tool"}), do: []

  defp row(%{content: content} = m) do
    if is_binary(content) and String.trim(content) != "", do: [{:msg, m}], else: []
  end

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
