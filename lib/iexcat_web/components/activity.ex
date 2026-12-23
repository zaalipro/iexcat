defmodule IexcatWeb.Activity do
  @moduledoc """
  What happened in the open conversation, in two places:

  - `search_bar/1` and `search_progress/1`, on the main screen: the web
    searches that are running or waiting. One is a glowing line below the orb,
    and a click unfolds its row. Several are beside the orb, each at the end of
    a thread that comes out of it; folded away, the threads are woven into one
    line. The `Strands` hook (assets/js/strands.js) draws all of that.
  - `activity/1`, the Activity tab: the same searches, then one line for each
    thing said or done (`entries/2`), and a reader below with the full text of
    the chosen line. The `Activity` hook (assets/js/activity.js) adds the
    arrow keys and Copy, and assets/js/sizes.js the reader's height and the
    size of its text.

  Tell me now, × and the reader's play button go to the session over the
  voice channel: the `Voice` hook finds them by `data-read`, `data-cancel`
  and `data-replay`, and a search by the `data-id` around them.
  """
  use IexcatWeb, :html

  import IexcatWeb.AttachmentComponents, only: [attached: 1]

  alias Iexcat.Searches
  alias Iexcat.Voice.Tools
  alias Phoenix.LiveView.JS

  @filters [all: "All", talk: "Talk", searches: "Searches", saved: "Saved"]
  # One line holds less than this; the reader has the rest.
  @line_length 200

  @doc "The filters of the Activity tab, as `{key, label}`."
  def filters, do: @filters

  ## The main screen

  attr :searches, :list, required: true, doc: "from AppLive.searches/1"
  attr :telling, :any, required: true, doc: "the id of the search being read out, or nil"
  attr :voice_off, :boolean, required: true
  attr :open, :boolean, required: true

  def search_bar(assigns) do
    {text, more} = search_line(assigns.searches, assigns.telling, assigns.voice_off)
    assigns = assign(assigns, text: text, more: more)

    ~H"""
    <button
      type="button"
      id="search-bar"
      class="search-bar"
      aria-expanded={to_string(@open)}
      aria-controls="search-list"
      title={if @open, do: "Fold away", else: "Show more"}
      phx-click="toggle_searches"
      phx-remove={JS.transition("is-gone", time: 450)}
    >
      <span class="track"></span>
      <span class="search-line">
        <span :if={!@open} id="search-line">
          <span>{@text}</span>
          <span :if={@more}>{" · " <> @more}</span>
        </span>
        <span :if={@open} id="search-title">
          {if length(@searches) == 1, do: "Web search", else: "#{length(@searches)} searches"}
        </span>
        <.icon name="hero-chevron-down" class="size-3" />
      </span>
    </button>
    """
  end

  attr :searches, :list, required: true, doc: "from AppLive.searches/1"
  attr :telling, :any, required: true, doc: "the id of the search being read out, or nil"
  attr :open, :boolean, required: true

  def search_progress(assigns) do
    assigns = assign(assigns, shared: shared_words(assigns.searches))

    ~H"""
    <div
      id="search-progress"
      class={["progress", length(@searches) > 1 && "fan", @open && "open"]}
      phx-hook="Strands"
      phx-remove={JS.transition("is-gone", time: 450)}
    >
      <ul
        id="search-list"
        role="list"
        aria-label="Web searches"
        class={[length(@searches) > 4 && "many"]}
      >
        <li
          :for={s <- @searches}
          id={"progress-#{s.id}"}
          data-id={s.id}
          data-status={status(s, @telling)}
          data-age={DateTime.diff(DateTime.utc_now(), s.inserted_at)}
          phx-remove={JS.transition("is-gone", time: 450)}
        >
          <div>
            <span class="node">
              <button
                :if={waiting?(s, @telling)}
                type="button"
                data-read
                title="Tell me now"
                aria-label={"Tell me now: #{s.query}"}
              >
                <.icon name="hero-play-solid" class="size-3" />
              </button>
            </span>
            <button
              type="button"
              class="search-open"
              aria-expanded="false"
              aria-controls={"more-#{s.id}"}
              title="Show the full text"
              phx-click={
                JS.toggle_class("more", to: "#progress-#{s.id}")
                |> JS.toggle_attribute({"aria-expanded", "true", "false"})
              }
            >
              <span class="search-query">
                <span :for={{shared?, words} <- runs(s.query, @shared)} class={[shared? && "shared"]}>{words}</span>
              </span>
              <span class="search-detail">{search_detail(s, @telling)}</span>
            </button>
            <button
              type="button"
              class="search-x"
              data-cancel
              title="Remove"
              aria-label={"Remove: #{s.query}"}
            >
              <.icon name="hero-x-mark" class="size-4" />
            </button>
            <div class="search-more" id={"more-#{s.id}"}>
              <div><.search_text search={s} status={status(s, @telling)} /></div>
            </div>
          </div>
        </li>
      </ul>
      <canvas id="strands" phx-update="ignore" aria-hidden="true"></canvas>
    </div>
    """
  end

  # Searches asked together are often the same but for a word: "best selling Kia
  # model", "best selling Ford model". What they share is dimmed.
  defp shared_words([_, _ | _] = searches) do
    searches
    |> Enum.map(&MapSet.new(words(&1.query)))
    |> Enum.reduce(&MapSet.intersection/2)
  end

  defp shared_words(_one), do: MapSet.new()

  defp words(query), do: query |> String.downcase() |> String.split()

  # The query as `{shared?, words}`, a new one wherever that changes.
  defp runs(query, shared) do
    if Enum.all?(words(query), &(&1 in shared)) do
      [{false, query}]
    else
      query
      |> String.split()
      |> Enum.chunk_by(&(String.downcase(&1) in shared))
      |> Enum.map(fn [word | _] = run ->
        {String.downcase(word) in shared, Enum.join(run, " ") <> " "}
      end)
    end
  end

  attr :search, :map, required: true
  attr :status, :string, required: true

  # All there is to read of a search.
  defp search_text(assigns) do
    ~H"""
    <p :if={@status == "running"} class="reader-note">The pages it finds will show here.</p>
    <p :if={@search.answer} class="search-text">{@search.answer}</p>
    <p :if={@search.error} class="reader-note">{@search.error}</p>
    <p :if={@status == "ready" and !@search.answer and @search.pages == []} class="reader-note">
      {found(@search)}
    </p>
    <.pages pages={@search.pages} />
    """
  end

  # The line's text and what follows it, which a long query doesn't push out.
  defp search_line(searches, telling, voice_off) do
    {told, rest} = Enum.split_with(searches, &(&1.id == telling))
    ready = Enum.count(rest, &(&1.status == "ready"))

    # Not while one still runs: the counts alone fill the line on a phone.
    hint =
      if voice_off and ready > 0 and not Enum.any?(rest, &(&1.status == "running")),
        do: "turn on voice to hear #{if ready == 1, do: "it", else: "them"}"

    case {told, rest} do
      {[one], []} -> {one.query, nil}
      {[one], _} -> {one.query, search_counts(rest, ~w(Ready Searching Failed))}
      {[], [one]} -> {"#{search_word(one.status)}: #{one.query}", hint}
      {[], _} -> {search_counts(rest, ~w(Searching Ready Failed)), hint}
    end
  end

  defp search_counts(searches, words) do
    counts = Enum.frequencies_by(searches, &search_word(&1.status))
    for(w <- words, n = counts[w], do: "#{n} #{String.downcase(w)}") |> Enum.join(", ")
  end

  defp search_word("running"), do: "Searching"
  defp search_word("ready"), do: "Ready"
  defp search_word("telling"), do: "Telling you"
  defp search_word(_failed_or_lost), do: "Failed"

  defp status(%{id: id}, id), do: "telling"
  defp status(%{status: "lost"}, _telling), do: "failed"
  defp status(%{status: status}, _telling), do: status

  # Whether it can be told: it ended, and isn't being told already.
  defp waiting?(search, telling), do: search.status != "running" and search.id != telling

  # What a search is doing, or the start of what it found. The Strands hook adds
  # the seconds while it runs.
  defp search_detail(search, telling) do
    case status(search, telling) do
      "telling" -> "Telling you now"
      "running" -> "Searching"
      "failed" -> search.error || "No result"
      "ready" -> search.answer || found(search) <> sites(search.pages)
    end
  end

  defp found(%{empty: true}), do: "Nothing found"
  defp found(%{pages: []}), do: "Found an answer"
  defp found(%{pages: [_]}), do: "Found 1 page"
  defp found(%{pages: pages}), do: "Found #{length(pages)} pages"

  defp sites([]), do: ""
  defp sites(pages), do: ": " <> (pages |> Enum.map(& &1.site) |> Enum.uniq() |> Enum.join(", "))

  attr :search, :map, required: true
  attr :telling, :any, required: true

  # On a phone, Tell me now goes back from Activity to the conversation, where
  # the answer or a refusal shows.
  defp search_actions(assigns) do
    ~H"""
    <span class="search-actions">
      <button
        :if={waiting?(@search, @telling)}
        type="button"
        class="search-read"
        data-read
        phx-click={JS.remove_class("side-open", to: "#app")}
        title="Tell me now"
        aria-label={"Tell me now: #{@search.query}"}
      >
        <.icon name="hero-play-solid" class="size-3" />
      </button>
      <button
        type="button"
        class="search-x"
        data-cancel
        title="Remove"
        aria-label={"Remove: #{@search.query}"}
      >
        <.icon name="hero-x-mark" class="size-4" />
      </button>
    </span>
    """
  end

  ## The Activity tab

  attr :transcript, :list, required: true
  attr :summary, :string, required: true
  attr :searches, :list, required: true
  attr :telling, :any, required: true
  attr :replaying, :any, required: true, doc: "the id of the answer being said again, or nil"
  attr :saying, :list, required: true, doc: "the answer being spoken or written, by sentence"
  attr :filter, :atom, required: true
  attr :reading, :string, required: true, doc: "the chosen line's id; nil follows the newest"
  attr :utc_offset, :integer, required: true, doc: "of the browser, in minutes"
  attr :today, Date, required: true, doc: "from today/1"

  def activity(assigns) do
    entries = assigns.transcript |> entries(assigns.summary) |> with_live(assigns.saying)
    shown = Enum.filter(entries, &(assigns.filter in [:all, &1.group]))
    newest = List.last(shown)
    search = Enum.find(assigns.searches, &(assigns.reading == "search-#{&1.id}"))
    entry = Enum.find(shown, newest, &(&1.id == assigns.reading))

    assigns =
      assign(assigns,
        entries: entries,
        days: Enum.chunk_by(shown, &day(&1.at, assigns.utc_offset)),
        oldest: List.first(shown),
        newest: newest,
        search: search,
        entry: if(search, do: nil, else: entry),
        filters: @filters
      )

    ~H"""
    <div :if={@entries != []} class="act-filters" role="group" aria-label="Show">
      <button
        :for={{key, label} <- @filters}
        type="button"
        id={"filter-#{key}"}
        aria-pressed={to_string(@filter == key)}
        phx-click="filter"
        phx-value-show={key}
      >
        {label}
      </button>
    </div>
    <%!-- It stays on the page while it is empty: adding it would scroll the
    list below it. --%>
    <ul id="searches" class="searches" role="list" aria-label="Web searches">
      <li
        :for={s <- @searches}
        id={"search-#{s.id}"}
        data-id={s.id}
        data-status={status(s, @telling)}
        class={[@search && @search.id == s.id && "on"]}
      >
        <button type="button" class="see" phx-click="read" phx-value-id={"search-#{s.id}"}>
          <.mark kind={status(s, @telling)} />
          <span class="search-query one-line">{s.query}</span>
          <span class="search-state sr-only">{search_word(status(s, @telling))}</span>
        </button>
        <.search_actions search={s} telling={@telling} />
      </li>
    </ul>
    <p :if={@newest == nil} class="act-empty">{empty(@filter, @entries)}</p>
    <div
      :if={@newest}
      id="transcript"
      class="entries"
      role="listbox"
      tabindex="0"
      aria-label="Conversation"
      aria-activedescendant={@entry && @entry.id}
    >
      <div>
        <%= for [first | _] = entries <- @days do %>
          <div class="day" role="presentation">
            {day_label(day(first.at, @utc_offset), @today)}
          </div>
          <%!-- The newest line sends no id: reading it follows the conversation. --%>
          <div
            :for={e <- entries}
            id={e.id}
            class={["entry", "is-#{e.kind}"]}
            role="option"
            aria-selected={to_string(@entry != nil and @entry.id == e.id)}
            phx-click="read"
            phx-value-id={if e.id == @newest.id, do: "", else: e.id}
          >
            <.mark kind={e.kind} />
            <span class="sr-only">{e.label}: </span><span class="one-line">{e.line}</span>
            <.icon :if={e.files != []} name="hero-paper-clip" class="size-4" />
          </div>
        <% end %>
      </div>
    </div>
    <.reader
      :if={@entry || @search}
      entry={@entry}
      search={@search}
      telling={@telling}
      replaying={@replaying}
      utc_offset={@utc_offset}
      first={@entry != nil and @entry.id == @oldest.id}
      last={@entry != nil and @entry.id == @newest.id}
    />
    """
  end

  defp empty(_filter, []), do: "Nothing said yet."
  defp empty(:searches, _entries), do: "No finished searches yet."
  defp empty(:saved, _entries), do: "Nothing saved yet."
  defp empty(_filter, _entries), do: "Nothing said yet."

  attr :entry, :any, required: true
  attr :search, :any, required: true
  attr :telling, :any, required: true
  attr :replaying, :any, required: true
  attr :utc_offset, :integer, required: true
  attr :first, :boolean, required: true
  attr :last, :boolean, required: true

  # The id changes with what is read, so each text starts at its top.
  defp reader(%{search: %{} = search} = assigns) do
    status = status(search, assigns.telling)
    assigns = assign(assigns, status: status, title: reading_title(status, search))

    ~H"""
    <section class="reader" id="reader" aria-label="Reader">
      <.resize_handle id="reader-resize" panel="reader" label="Reader height" />
      <header>
        <span class="reader-title">
          <.mark kind={@status} /><span class="one-line">{@title}</span>
        </span>
        <.reader_text_size />
      </header>
      <div class="reader-body" id={"reader-search-#{@search.id}"}>
        <p class="reader-text">{@search.query}</p>
        <.search_text search={@search} status={@status} />
      </div>
    </section>
    """
  end

  defp reader(assigns) do
    ~H"""
    <section class="reader" id="reader" aria-label="Reader">
      <.resize_handle id="reader-resize" panel="reader" label="Reader height" />
      <header>
        <%!-- The buttons keep the focus, or the next Space would be
        push-to-talk. So they are never `disabled`, and the mark isn't next to
        them: LiveView replaces what follows a component that changed. --%>
        <span class="reader-title">
          <.mark kind={@entry.kind} />
          <span class="one-line">{reading_title(@entry, @utc_offset)}</span>
        </span>
        <button
          :if={id = answer_id(@entry)}
          type="button"
          id="reader-replay"
          class="reader-replay"
          data-replay={id}
          aria-pressed={to_string(@replaying == id)}
          aria-label="Say this answer again"
          title={if @replaying == id, do: "Stop", else: "Say it again"}
        >
          <.icon name="hero-play-solid" class="size-3 i-play" />
          <.icon name="hero-stop-solid" class="size-3 i-stop" />
        </button>
        <.reader_text_size />
        <button
          type="button"
          id="reader-previous"
          data-step="-1"
          aria-disabled={to_string(@first)}
          aria-label="Previous"
          title="Previous"
        >
          <.icon name="hero-chevron-up" class="size-4" />
        </button>
        <button
          type="button"
          id="reader-next"
          data-step="1"
          aria-disabled={to_string(@last)}
          aria-label="Next"
          title="Next"
        >
          <.icon name="hero-chevron-down" class="size-4" />
        </button>
      </header>
      <div class="reader-body" id={"reader-#{@entry.id}"}>
        <.attached files={@entry.files} />
        <p class="reader-text">{@entry.text}</p>
        <p :if={@entry.note} class="reader-note">{@entry.note}</p>
        <.pages :if={@entry.kind == :search} pages={Searches.pages(@entry.digest)} />
        <button :if={@entry.kind == :answer} type="button" class="reader-copy" data-copy>
          Copy answer
        </button>
      </div>
    </section>
    """
  end

  defp reader_text_size(assigns) do
    ~H"""
    <button
      :for={
        {by, icon, label} <- [{-1, "hero-minus", "Smaller text"}, {1, "hero-plus", "Larger text"}]
      }
      type="button"
      id={"reader-text-#{if by < 0, do: "smaller", else: "larger"}"}
      data-reader-text={by}
      aria-label={label}
      title={label}
    >
      <.icon name={icon} class="size-4" />
    </button>
    """
  end

  # The message to say again: an answer that is saved.
  defp answer_id(%{kind: :answer, id: "msg-" <> id}) when id != "live", do: String.to_integer(id)
  defp answer_id(_entry), do: nil

  defp reading_title(%{kind: :summary, label: label}, _utc_offset), do: label
  defp reading_title(%{id: "msg-live", label: label}, _utc_offset), do: label

  defp reading_title(%{label: label, at: at}, utc_offset),
    do: "#{label} at #{time(at, utc_offset)}"

  defp reading_title("running", _search), do: "Searching the web"
  defp reading_title("telling", _search), do: "Reading it out now"
  defp reading_title("failed", _search), do: "Search failed"

  defp reading_title("ready", search) do
    seconds = DateTime.diff(search.finished_at, search.inserted_at, :millisecond) / 1000
    "#{found(search)} in #{:erlang.float_to_binary(seconds, decimals: 1)} s"
  end

  attr :pages, :list, required: true

  defp pages(assigns) do
    ~H"""
    <ul :if={@pages != []} class="reader-pages" role="list">
      <li :for={page <- @pages}>
        <a href={page.url} target="_blank" rel="noopener noreferrer nofollow">
          <span class="one-line">{page.title}</span><span>{page.site}</span>
        </a>
      </li>
    </ul>
    """
  end

  attr :kind, :any, required: true

  # You are a voice wave and the assistant is its orb, so the two are told
  # apart at a glance.
  defp mark(%{kind: :you} = assigns) do
    ~H"""
    <span class="mark mark-you" aria-hidden="true">
      <svg viewBox="0 0 20 20" stroke="currentColor" stroke-width="2" stroke-linecap="round">
        <path d="M2.5 9v2M6.25 6v8M10 3v14M13.75 7v6M17.5 9v2" />
      </svg>
    </span>
    """
  end

  defp mark(%{kind: kind} = assigns) when kind in [:answer, "telling"] do
    ~H"""
    <span class="mark mark-answer" aria-hidden="true">
      <svg viewBox="0 0 20 20" fill="currentColor">
        <circle cx="10" cy="10" r="2.5" /><circle cx="10" cy="4.6" r="1.7" />
        <circle cx="10" cy="15.4" r="1.7" /><circle cx="4.6" cy="10" r="1.7" />
        <circle cx="15.4" cy="10" r="1.7" /><circle cx="4.9" cy="4.9" r="1" />
        <circle cx="15.1" cy="4.9" r="1" /><circle cx="4.9" cy="15.1" r="1" />
        <circle cx="15.1" cy="15.1" r="1" />
      </svg>
    </span>
    """
  end

  defp mark(%{kind: "running"} = assigns) do
    ~H"""
    <span class="mark mark-ring" aria-hidden="true">
      <svg viewBox="0 0 18 18" fill="none" stroke-width="2">
        <circle cx="9" cy="9" r="7" /><circle cx="9" cy="9" r="7" class="arc" />
      </svg>
    </span>
    """
  end

  defp mark(assigns) do
    ~H"""
    <span class={["mark", @kind == "ready" && "mark-ready"]} aria-hidden="true">
      <.icon name={mark_icon(@kind)} class="size-4" />
    </span>
    """
  end

  defp mark_icon("ready"), do: "hero-check-circle-solid"
  defp mark_icon(kind) when kind in ["failed", :failed], do: "hero-exclamation-circle"
  defp mark_icon(:search), do: "hero-magnifying-glass"
  defp mark_icon(:saved), do: "hero-bookmark"
  defp mark_icon(:forgotten), do: "hero-trash"
  defp mark_icon(:notes), do: "hero-pencil"
  defp mark_icon(:summary), do: "hero-archive-box"

  ## The lines

  @doc """
  The conversation as one entry per thing said or done, oldest first:

  - `:kind`, which picks the marker, and `:group`, the filter that shows it
  - `:line`, the start of it, shown on a single line, and `:text`, the full text
  - `:label`, what it is ("You said"), and `:at`, when
  - `:note`, a sentence under the text, or nil, `:digest`, a search's results,
    and `:files`, what the user attached

  Compacted messages come first, then the summary that replaced them, then the
  rest. A search is one entry, once it was read out; the call that started it
  has none, and neither have empty messages.
  """
  def entries(messages, summary) do
    {compacted, active} = Enum.split_while(messages, & &1.compacted)

    marker =
      if summary not in [nil, ""] and compacted != [] do
        line = "Earlier turns were summarized to save space"
        last = List.last(compacted)

        [
          entry(:summary, :talk, "What was said before", summary, %{last | id: "summary"},
            line: line
          )
        ]
      else
        []
      end

    Enum.flat_map(compacted, &row/1) ++ marker ++ Enum.flat_map(active, &row/1)
  end

  # The answer still being spoken or written comes last. What was heard of it
  # is a row of its own already, which it stands in for.
  defp with_live(entries, []), do: entries

  defp with_live(entries, saying) do
    text = Enum.join(saying, " ")
    turn = Enum.reverse(entries) |> Enum.take_while(&(&1.kind not in [:you, :search]))
    heard = Enum.find(turn, &(&1.kind == :answer and String.starts_with?(text, &1.text)))
    now = %{id: "live", inserted_at: DateTime.utc_now()}
    List.delete(entries, heard) ++ [entry(:answer, :talk, "Answering now", text, now)]
  end

  defp entry(kind, group, label, text, message, opts \\ []) do
    %{
      id: "msg-#{message.id}",
      kind: kind,
      group: group,
      label: label,
      line: String.slice(opts[:line] || text, 0, @line_length),
      text: text,
      note: opts[:note],
      digest: opts[:digest],
      files: opts[:files] || [],
      at: message.inserted_at
    }
  end

  # Labelled by the row's result (Iexcat.Voice.Tools.run/3): a refused call,
  # or one with bad arguments, saved nothing.
  defp row(%{role: "tool", tool_name: "save_memory", content: "Saved to memory."} = m) do
    text = m.tool_args["text"]
    text = if is_binary(text) and String.trim(text) != "", do: text, else: "Saved to memory"
    [entry(:saved, :saved, "Saved to memory", text, m)]
  end

  defp row(%{role: "tool", tool_name: "save_memory"} = m),
    do: [entry(:failed, :saved, "Memory not saved", "Memory not saved", m, note: m.content)]

  defp row(%{role: "tool", tool_name: "forget_memory", content: "Removed from memory."} = m),
    do: [entry(:forgotten, :saved, "Forgotten", Enum.join(m.tool_args["lines"], "\n"), m)]

  defp row(%{role: "tool", tool_name: "forget_memory", content: "Corrected in memory."} = m) do
    note = "Instead of: " <> Enum.join(m.tool_args["lines"], ", ")
    [entry(:saved, :saved, "Memory corrected", Tools.replacement(m.tool_args), m, note: note)]
  end

  defp row(%{role: "tool", tool_name: "forget_memory"} = m),
    do: [entry(:failed, :saved, "Memory not changed", "Memory not changed", m, note: m.content)]

  defp row(%{role: "tool", tool_name: "update_notes", content: "Notes updated."} = m) do
    note = "You can read them in the Notes tab."
    [entry(:notes, :saved, "Notes updated", "Notes updated", m, note: note)]
  end

  defp row(%{role: "tool", tool_name: "update_notes"} = m),
    do: [entry(:failed, :saved, "Notes not updated", "Notes not updated", m, note: m.content)]

  defp row(%{role: "event", tool_args: args} = m) do
    query = Searches.clean_query(args["query"])

    if args["failed"] == true do
      [entry(:failed, :searches, "Search failed", query, m, note: m.content)]
    else
      note = if Searches.empty?(m.content), do: "Nothing found."
      [entry(:search, :searches, "Search finished", query, m, note: note, digest: m.content)]
    end
  end

  defp row(%{role: "user", attachments: [_ | _] = files} = m) do
    line = if m.content in [nil, ""], do: Enum.map_join(files, ", ", & &1.name)
    [entry(:you, :talk, "You said", m.content || "", m, line: line, files: files)]
  end

  defp row(%{role: role, content: content} = m) when role in ["user", "assistant"] do
    cond do
      not is_binary(content) or String.trim(content) == "" -> []
      role == "user" -> [entry(:you, :talk, "You said", content, m)]
      m.interrupted -> [entry(:answer, :talk, "Stopped", content, m)]
      true -> [entry(:answer, :talk, "Answered", content, m)]
    end
  end

  defp row(_tool), do: []

  ## Times, in the browser's own time

  defp local(at, utc_offset), do: DateTime.add(at, utc_offset, :minute)
  defp day(at, utc_offset), do: at |> local(utc_offset) |> DateTime.to_date()
  defp time(at, utc_offset), do: at |> local(utc_offset) |> Calendar.strftime("%H:%M")

  @doc """
  The browser's date. An assign of the page, not read while rendering: only a
  changed assign turns the heading "Today" into "Yesterday" after midnight.
  """
  def today(utc_offset), do: day(DateTime.utc_now(), utc_offset)

  defp day_label(date, today) do
    case Date.diff(today, date) do
      0 -> "Today"
      1 -> "Yesterday"
      _ when date.year == today.year -> Calendar.strftime(date, "%-d %B")
      _ -> Calendar.strftime(date, "%-d %B %Y")
    end
  end
end
