defmodule Iexcat.Voice.SessionServer do
  @moduledoc """
  One live voice session: Ears, then the Brain (streaming, with tools), the
  sentence splitter and the Mouth.

  The attached channel drives it with `client/2` and receives
  `{:session_event, event}`:

    * `{:state, :idle | :listening | :thinking | :speaking | :chatting}`
    * `{:caption, :user | :assistant, text, final?}`
    * `{:audio, turn, idx, rate, pcm}`, then `{:sentence_done, turn, idx}`
    * `{:toast, text}`, `{:error, text}` and `:taken_over`

  State, captions and toasts are also broadcast on `"session:<id>"`.

  Each reply runs in one `Task` tagged with a turn id that only grows.
  Interrupting kills the task and bumps the id, so nothing from the old turn
  reaches the client. Speech that starts while a reply is still thinking
  holds the reply instead: it goes on, but nothing it would play or show
  reaches the client until the speech is transcribed. Words then cancel it
  and join the user's turn; a blank turn (noise) lets it go on. With Groq or
  Cohere Ears, words that join a spoken user message are transcribed once
  more, joined after its audio, and that transcript replaces the message.

  The Mouth runs at most two sentences ahead of what the
  client confirmed `played`. Only played sentences are saved unless the reply
  is delivered as text. Settings are read when the user starts talking, so changes apply
  from the next turn. Compaction after a reply runs in its own task once the
  reply task is done, so the session is already listening again and a new
  turn does not stop it. The process stops after 10 minutes with no channel
  attached, or paused, but never while a web search runs.

  A reply's `web_search` call starts the search here, in a task of this
  process, which alone writes search rows: the reply task may be killed at
  any moment. A finished search waits in the delivery queue. A search still
  running when the process ends is lost: `terminate/2` marks it, or after a
  crash the next process does.

  A `search_details` call reads a finished search's results here too. In
  the tool rounds after it, the reply can't save memory, edit the notes or
  start a search, and a call refused there is saved without its arguments,
  as is any call a delivery gets. An answer written after reading results
  is saved flagged `web`.

  Finished searches are read out one at a time, in the order they finished
  (`Iexcat.Voice.Delivery` keeps the queue and decides what counts as
  heard). In continuous voice, an answer starts after a quiet gap: the
  session listens on an attached channel, and nothing runs, is held, is
  being said or waits for an answer. After a push-to-talk reply, the
  waiting answers follow it straight away, one after another, while the
  browser's speaker is still open, and the hold key during one starts a new
  turn. An answer is a reply with no user message and no tools, after an
  `event` row that carries the search's results. An answer that wasn't
  heard goes back to the front of the queue, and any stop pauses the queue
  until the next user message. `read_search/2` reads one out as text
  instead, and `cancel_search/2` drops one.
  """

  use GenServer, restart: :transient

  require Logger

  alias Iexcat.{Brain, Projects, ProviderError, Searches, Sessions, Settings}
  alias Iexcat.Brain.Request
  alias Iexcat.Searches.{Runner, Search}

  alias Iexcat.Voice.{
    Compactor,
    Delivery,
    Ears,
    Mouth,
    Prompt,
    Sentences,
    SessionSupervisor,
    Tools
  }

  @registry Iexcat.Voice.Registry
  @idle_ms :timer.minutes(10)
  # Sentences the Mouth may synthesize beyond the last one the client played.
  @ahead 2
  # Tool rounds per reply. After them, one more response's calls are refused,
  # and any later ones are dropped.
  @max_rounds 3
  # The digests of one search_details call share this many characters, so
  # that reading ten doesn't go over a small provider limit.
  @max_details 12_000
  # A web_search call's `say` is cut to this many characters.
  @max_say 200
  # The largest search number: SQLite's largest rowid. A larger one makes the
  # database raise, so it never reaches a query.
  @max_search_id 9_223_372_036_854_775_807
  # What a reply can't run in the rounds after one that called search_details.
  @after_web ~w(save_memory update_notes web_search)
  # The server never blocks on a provider: transcription runs in a task.
  @call_timeout 15_000
  @speech {__MODULE__, :speech}
  @crashed "Something went wrong with that reply. Try again."
  @empty_reply "The Brain sent an empty reply."

  @type event ::
          :start
          | :ptt_start
          | :pause
          | :turn_start
          | {:audio, binary()}
          | :turn_end
          | :interrupt
          | {:played, turn :: integer(), idx :: integer()}

  defstruct [
    :session_id,
    :turn,
    :channel,
    :channel_ref,
    :ears,
    :settings,
    :task,
    :transcribing,
    :compaction,
    :reply,
    :held,
    :pending_user,
    # %{id: message_id, pcm: binary} of the latest voice user message, while
    # more speech may still join it (Groq and Cohere Ears only).
    :user_audio,
    :idle_timer,
    # {timer, ref} of the quiet gap before the next answer is read out.
    :gap,
    # {timer, turn} of the deadline for the first sentence's played
    # acknowledgement, while an answer is read out.
    :ack,
    deferred: [],
    one_shot: false,
    state: :idle,
    # The running web searches by task ref: %{search:, task:, timer:}, where
    # timer is the search's deadline.
    searches: %{},
    # The finished searches waiting to be read out.
    delivery: %Delivery{}
  ]

  ## API

  def start_link(session_id),
    do:
      GenServer.start_link(__MODULE__, session_id,
        name: {:via, Registry, {@registry, session_id}}
      )

  @doc "The session's process, started if needed. A deleted session gets none."
  @spec ensure_started(integer()) :: {:ok, pid()} | {:error, term()}
  def ensure_started(session_id) do
    case Registry.lookup(@registry, session_id) do
      [{pid, _}] ->
        {:ok, pid}

      [] ->
        with %Sessions.Session{} <- Sessions.get_session(session_id),
             {:ok, pid} <- SessionSupervisor.start_session(session_id) do
          {:ok, pid}
        else
          nil -> {:error, :not_found}
          {:error, {:already_started, pid}} -> {:ok, pid}
          error -> error
        end
    end
  end

  @doc """
  Stops the session's process, if one runs, and returns once it has ended:
  its reply, transcription and compaction stop with it. Called before the
  session's rows are deleted, so nothing it is doing writes to them afterwards.
  """
  @spec stop(integer()) :: :ok
  def stop(session_id) do
    for {pid, _} <- Registry.lookup(@registry, session_id) do
      try do
        GenServer.stop(pid, :shutdown, @call_timeout)
      catch
        # It ended on its own meanwhile.
        :exit, _reason -> :ok
      end
    end

    :ok
  end

  @doc """
  Makes `channel_pid` the session's client. The newest channel wins: the
  previous one gets `{:session_event, :taken_over}`, and a reply in progress
  ends, since the new client never got its earlier audio.
  """
  @spec attach(pid(), pid()) :: %{state: atom(), turn: integer()}
  def attach(pid, channel_pid), do: GenServer.call(pid, {:attach, channel_pid}, @call_timeout)

  @doc "Forwards a client event. Events from a channel that is not attached are ignored."
  @spec client(pid(), event()) :: :ok
  def client(pid, event), do: GenServer.cast(pid, {:client, self(), event})

  @spec text(pid(), String.t(), boolean()) :: :ok | {:error, String.t()}
  def text(pid, text, audio?),
    do: GenServer.call(pid, {:text, self(), text, audio?}, @call_timeout)

  @doc """
  Reads out the waiting search `id` now, as text. In continuous voice it
  becomes the next one spoken instead.
  """
  @spec read_search(pid(), integer()) :: :ok | {:error, String.t()}
  def read_search(pid, id), do: GenServer.call(pid, {:read_search, self(), id}, @call_timeout)

  @doc "Drops search `id`: a running search is stopped, a finished one is never read out."
  @spec cancel_search(pid(), integer()) :: :ok | {:error, String.t()}
  def cancel_search(pid, id), do: GenServer.call(pid, {:cancel_search, self(), id}, @call_timeout)

  ## Server

  @impl true
  def init(session_id) do
    Process.flag(:trap_exit, true)
    # Seconds since the epoch: turn ids keep growing across restarts, so a
    # client never takes a new turn for a stale one.
    s = %__MODULE__{session_id: session_id, turn: System.os_time(:second)}
    {:ok, schedule_idle(s), {:continue, :searches}}
  end

  # Searches still running had their tasks in a process that is gone, so
  # they are lost. An event row whose search wasn't heard is left by a
  # delivery cut off by a crash; that search is still queued, so its answer
  # is read out again. Then the queue is loaded.
  @impl true
  def handle_continue(:searches, s) do
    :ok = Searches.lose_running(s.session_id)
    :ok = Searches.delete_undelivered_events(s.session_id)
    {:noreply, %{s | delivery: Delivery.new(Searches.queue(s.session_id))}}
  end

  # Every attach also broadcasts the state: a page that just (re)mounted
  # shows idle until it hears otherwise.
  @impl true
  def handle_call({:attach, pid}, _from, %{channel: pid} = s),
    do: {:reply, %{state: s.state, turn: s.turn}, broadcast_state(s)}

  # The new channel never got the earlier audio, so an answer being read out
  # was lost unless its first sentence was played. It hears no answers until
  # it starts voice itself.
  def handle_call({:attach, pid}, _from, s) do
    if s.channel do
      Process.demonitor(s.channel_ref, [:flush])
      send(s.channel, {:session_event, :taken_over})
    end

    # A new channel cannot receive the previous keyboard's release event.
    s = if s.one_shot, do: pause(%{s | channel: nil}, :lost), else: s

    s =
      %{s | channel: pid, channel_ref: Process.monitor(pid), deferred: []}
      |> voice(false)
      |> stop_reply(:lost)
      |> cancel_ears()
      |> schedule_idle()
      |> broadcast_state()

    {:reply, %{state: s.state, turn: s.turn}, s}
  end

  def handle_call({:text, from, text, audio?}, _from, %{channel: from} = s) do
    text = String.trim(text)
    settings = Settings.get()

    cond do
      text == "" or byte_size(text) > 32_000 or String.length(text) > 8_000 ->
        {:reply, {:error, "Enter a message of up to 8,000 characters."}, s}

      s.transcribing != nil ->
        {:reply, {:error, "Wait for transcription to finish before sending."}, s}

      settings["brain"]["base_url"] in [nil, ""] or settings["brain"]["model"] in [nil, ""] ->
        {:reply, {:error, "Choose a Brain endpoint and model in Settings."}, s}

      true ->
        mode = if audio? and s.state not in [:idle, :chatting], do: :voice, else: :text
        s = s |> stop_reply() |> cancel_ears()
        save_text(s, settings, text, mode)
    end
  end

  def handle_call({:text, _from, _text, _audio?}, _caller, s),
    do: {:reply, {:error, "This session is open on another device."}, s}

  def handle_call({:read_search, from, id}, _from, %{channel: from} = s) do
    cond do
      busy?(s) ->
        {:reply, {:error, "Wait until iexcat has finished."}, s}

      not Enum.any?(s.delivery.queue, &(&1.id == id)) ->
        {:reply, {:error, "That result isn't waiting."}, s}

      # A question whose reply was stopped while thinking is answered first,
      # and nothing is read out before the user speaks again (quiet?/1), so
      # the click changes nothing.
      s.delivery.voice and s.pending_user != nil ->
        message = "Your stopped question comes first. Say something, and this result follows."
        {:reply, {:error, message}, s}

      # The click asks for that answer, as a message would: it lifts the
      # pause after a stop, and the rest of the queue goes on after it.
      s.delivery.voice ->
        {:reply, :ok, resume(%{s | delivery: Delivery.move_front(s.delivery, id)})}

      true ->
        s = start_delivery(s, :text, id)
        # Nothing started when its row was no longer waiting.
        {:reply, if(s.reply, do: :ok, else: {:error, "That result isn't waiting."}), s}
    end
  end

  def handle_call({:cancel_search, from, id}, _from, %{channel: from} = s) do
    running = Enum.find(s.searches, fn {_ref, entry} -> entry.search.id == id end)
    queued = Enum.find(s.delivery.queue, &(&1.id == id))

    cond do
      running -> {:reply, :ok, cancel_running(s, running)}
      queued -> {:reply, :ok, drop_queued(s, queued)}
      reading?(s, id) -> {:reply, :ok, stop_reply(s, :cancelled)}
      true -> {:reply, {:error, "That search isn't running or waiting."}, s}
    end
  end

  def handle_call({request, _from, _id}, _caller, s)
      when request in [:read_search, :cancel_search],
      do: {:reply, {:error, "This session is open on another device."}, s}

  # A web_search call of the current reply task. Its tool row is saved here:
  # `"_searching"` marks it with the queries now being searched, which the
  # transcript shows. The reply says whether that is all of the call's queries.
  def handle_call(
        {:web_search, turn, call},
        {pid, _tag},
        %{task: %Task{pid: pid}, turn: turn} = s
      ) do
    {results, s} = web_searches(s, call.arguments)
    text = Enum.map_join(results, "\n", &elem(&1, 1))
    searching = for {query, _text} when is_binary(query) <- results, do: query

    {:ok, _} =
      Sessions.add_message(s.session_id, %{
        role: "tool",
        tool_name: "web_search",
        tool_args: Map.put(call.arguments, "_searching", searching),
        tool_call_id: call.id,
        content: text
      })

    {:reply, {:ok, text, length(searching) == length(results)}, s}
  end

  # The reply was stopped while its call waited here: nothing starts.
  def handle_call({:web_search, _turn, _call}, _from, s),
    do: {:reply, {:ok, refused("This reply was stopped."), false}, s}

  # A search_details call of the current reply task. Its tool row is saved
  # here with the parsed ids, never the raw ones: `"_read"` lists the
  # searches whose results the row holds, which later requests see only as a
  # stub. An answer written after reading results is flagged `web`.
  def handle_call(
        {:search_details, turn, call},
        {pid, _tag},
        %{task: %Task{pid: pid}, turn: turn} = s
      ) do
    ids = search_numbers(call.arguments)
    {text, read, told} = search_details(s, ids)
    args = if read == [], do: %{"ids" => ids}, else: %{"ids" => ids, "_read" => read}

    {:ok, _} =
      Sessions.add_message(s.session_id, %{
        role: "tool",
        tool_name: "search_details",
        tool_args: args,
        tool_call_id: call.id,
        content: text
      })

    s = if read == [], do: s, else: put_in(s.reply.web, true)
    {:reply, {:ok, text, read}, reading(s, told)}
  end

  # The reply was stopped while its call waited here: nothing is read.
  def handle_call({:search_details, _turn, _call}, _from, s),
    do: {:reply, {:ok, "search_details can't run now: This reply was stopped.", []}, s}

  @impl true
  def handle_cast({:client, from, event}, %{channel: from} = s),
    do: {:noreply, handle_client(event, s)}

  def handle_cast({:client, _from, _event}, s), do: {:noreply, s}

  # The tool already ran, so its row is kept even if the turn has moved on.
  @impl true
  def handle_info({:turn, _turn, {:tool_message, attrs}}, s) do
    {:ok, _} = Sessions.add_message(s.session_id, attrs)
    {:noreply, s}
  end

  def handle_info({:turn, turn, event}, %{turn: turn, reply: %{}} = s),
    do: {:noreply, turn_event(event, s)}

  def handle_info({:turn, _stale, _event}, s), do: {:noreply, s}

  def handle_info({ref, result}, %{task: %Task{ref: ref}} = s) do
    Process.demonitor(ref, [:flush])
    {:noreply, reply_ended(%{s | task: nil}, result)}
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, %{task: %Task{ref: ref}} = s) do
    Logger.error("Session #{s.session_id}: the reply crashed (#{crash_kind(reason)})")
    {:noreply, reply_ended(%{s | task: nil}, :crashed)}
  end

  # The user's words are in: reply, then replay what the client sent meanwhile.
  # A held reply goes on only if that holds no more speech.
  def handle_info({ref, {result, heard}}, %{transcribing: %Task{ref: ref}} = s) do
    Process.demonitor(ref, [:flush])
    deferred = Enum.reverse(s.deferred)
    s = %{s | transcribing: nil, deferred: []} |> transcribed(result, heard)
    {:noreply, deferred |> Enum.reduce(s, &handle_client/2) |> maybe_release()}
  end

  # What the client sent meanwhile is replayed as after a transcript: a
  # rehold's ptt_start must still get its listening. A held reply goes on
  # only once that holds no more speech.
  def handle_info({:DOWN, ref, :process, _pid, reason}, %{transcribing: %Task{ref: ref}} = s) do
    Logger.error("Session #{s.session_id}: transcription crashed (#{crash_kind(reason)})")
    deferred = Enum.reverse(s.deferred)
    s = %{s | transcribing: nil, deferred: []} |> notify({:error, @crashed})
    s = if is_list(s.held), do: s, else: listen(s)
    {:noreply, deferred |> Enum.reduce(s, &handle_client/2) |> maybe_release()}
  end

  def handle_info({ref, :ok}, %{compaction: %Task{ref: ref}} = s) do
    Process.demonitor(ref, [:flush])
    {:noreply, arm_gap(%{s | compaction: nil})}
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, %{compaction: %Task{ref: ref}} = s) do
    Logger.error("Session #{s.session_id}: compaction crashed (#{crash_kind(reason)})")
    {:noreply, arm_gap(%{s | compaction: nil})}
  end

  def handle_info({ref, result}, %{searches: searches} = s) when is_map_key(searches, ref) do
    Process.demonitor(ref, [:flush])
    {:noreply, search_ended(s, ref, result)}
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, %{searches: searches} = s)
      when is_map_key(searches, ref) do
    Logger.error("Session #{s.session_id}: a search crashed (#{crash_kind(reason)})")
    {:noreply, search_ended(s, ref, {:error, "The search crashed."})}
  end

  # The deadline covers the whole provider chain. A result that arrived
  # meanwhile still counts.
  def handle_info({:search_deadline, ref}, %{searches: searches} = s)
      when is_map_key(searches, ref) do
    result =
      case Task.shutdown(searches[ref].task, :brutal_kill) do
        {:ok, result} -> result
        _killed -> {:error, "It took longer than 60 seconds."}
      end

    {:noreply, search_ended(s, ref, result)}
  end

  # Nobody is listening any more: the session is idle until a client starts
  # it again (the voice client does so itself when it rejoins after a drop).
  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{channel_ref: ref} = s) do
    s =
      %{s | channel: nil, channel_ref: nil, deferred: []}
      |> voice(false)
      |> stop_reply(:lost)
      |> cancel_ears()
      |> set_state(:idle)

    {:noreply, s}
  end

  # The gate is checked again: the timer may have fired just as it closed.
  def handle_info({:delivery_gap, ref}, %{gap: {_timer, ref}} = s) do
    s = %{s | gap: nil}
    {:noreply, if(quiet?(s), do: start_delivery(s, :voice), else: s)}
  end

  # The browser never acknowledged the answer's first sentence (a tab in the
  # background, say), so it stops as an interrupt would. Only the deadline
  # of the answer being read out counts.
  def handle_info(
        {:ack_timeout, turn},
        %{ack: {_timer, turn}, turn: turn, reply: %{delivery: %{}}} = s
      ),
      do: {:noreply, stop_reply(%{s | ack: nil}, :ack_timeout)}

  def handle_info({:ears_partial, text}, %{ears: ears} = s) when ears != nil,
    do: {:noreply, notify(s, {:caption, :user, text, false})}

  # Never while searches run: the last one to end arms the timer again.
  def handle_info({:idle_timeout, ref}, %{idle_timer: {_timer, ref}} = s) do
    if unattended?(s) and s.searches == %{},
      do: {:stop, :normal, s},
      else: {:noreply, %{s | idle_timer: nil}}
  end

  # Exits of finished tasks, stale monitors and timers, late partials.
  def handle_info(_other, s), do: {:noreply, s}

  # Search tasks are linked, but a normal stop doesn't end them.
  @impl true
  def terminate(_reason, s) do
    s |> kill_task() |> cancel_ears()
    for {_ref, %{task: task}} <- s.searches, do: Task.shutdown(task, :brutal_kill)
    Searches.lose_running(s.session_id)
  end

  ## Client events

  # Stop must win over queued audio, even when transcription is waiting on a provider.
  defp handle_client(:pause, s), do: pause(s)

  defp handle_client(event, %{transcribing: %Task{}} = s),
    do: %{s | deferred: [event | s.deferred]}

  defp handle_client(event, s), do: client_event(event, s)

  # Ends continuous voice. `outcome` is how a reply stopped here ends, for an
  # answer being read out (end_delivery/2).
  defp pause(s, outcome \\ :stopped) do
    if s.transcribing, do: Task.shutdown(s.transcribing, :brutal_kill)

    %{s | transcribing: nil, deferred: []}
    |> voice(false)
    |> stop_reply(outcome)
    |> cancel_ears()
    |> set_state(:idle)
  end

  # Continuous voice starts: waiting answers are read out from now on
  # (listen/1 arms the gap through set_state/2).
  defp client_event(:start, %{state: :idle} = s), do: s |> voice(true) |> listen()
  defp client_event(:start, s), do: s |> voice(true) |> arm_gap()

  defp client_event(:ptt_start, %{state: state} = s) when state in [:idle, :listening] do
    s |> cancel_ears() |> begin_ears() |> Map.put(:one_shot, true) |> set_state(:listening)
  end

  # The hold key during a push-to-talk reply, or an answer read out after
  # one. The reply stops as an interrupt would (a thinking reply's question
  # stays pending), and a new turn starts on the browser's open audio.
  # stop_reply/2 can't do it: with one_shot set it goes idle, and idle
  # closes that audio.
  defp client_event(:ptt_start, %{state: state, one_shot: true, reply: %{} = reply} = s)
       when state in [:thinking, :speaking] do
    pending = if state == :thinking, do: reply.user

    %{drop_reply(s, :stopped) | pending_user: pending}
    |> cancel_ears()
    |> begin_ears()
    |> set_state(:listening)
  end

  defp client_event(:ptt_start, s), do: s

  # Speech restarts the quiet gap, even when it changes no state: the gate
  # stays shut while the Ears are open.
  defp client_event(:turn_start, s), do: s |> turn_start() |> arm_gap()

  # A turn that reaches the Ears' 60 s cap ends as if turn_end had arrived.
  defp client_event({:audio, pcm}, %{ears: ears} = s) when ears != nil do
    s = %{s | ears: Ears.audio(ears, pcm)}
    if Ears.full?(s.ears), do: end_user_turn(s), else: s
  end

  defp client_event({:audio, _pcm}, s), do: s
  defp client_event(:turn_end, %{ears: nil} = s), do: s
  defp client_event(:turn_end, s), do: end_user_turn(s)
  defp client_event(:interrupt, s), do: stop_reply(s)
  defp client_event({:played, turn, idx}, s), do: played(s, turn, idx)

  defp turn_start(%{state: :idle} = s), do: s
  defp turn_start(%{one_shot: true} = s), do: s
  defp turn_start(%{ears: nil, state: :thinking, reply: %{}, held: nil} = s), do: hold(s)

  # More speech before the held reply may go on: it stays held.
  defp turn_start(%{ears: nil, held: held} = s) when is_list(held),
    do: s |> listen() |> begin_ears()

  defp turn_start(%{ears: nil} = s), do: s |> stop_reply() |> begin_ears()
  defp turn_start(s), do: s

  defp begin_ears(s) do
    settings = Settings.get()
    %{s | settings: settings, ears: Ears.begin(settings, self())}
  end

  defp cancel_ears(%{ears: nil} = s), do: s

  defp cancel_ears(s) do
    Ears.cancel(s.ears)
    %{s | ears: nil}
  end

  # Transcribing can take long (an upload, a rate-limit wait), so it runs in
  # a task: the server stays free for attach and the other calls meanwhile.
  defp end_user_turn(s) do
    {ears, prior, session_id} = {s.ears, merge_audio(s), s.session_id}
    task = Task.async(fn -> transcribe_turn(ears, prior, session_id) end)
    %{set_state(s, :thinking) | ears: nil, transcribing: task}
  end

  # The kept audio of the user message that this turn's words would join.
  defp merge_audio(s) do
    target =
      case s do
        %{pending_user: %{} = pending} -> pending
        %{held: held, reply: %{user: user}} when is_list(held) -> user
        _ -> nil
      end

    case {target, s.user_audio} do
      {%{id: id}, %{id: id}} -> s.user_audio
      _ -> nil
    end
  end

  # The turn alone decides blank or words, as the hold needs. Words that join
  # a message with kept audio are then transcribed once more, joined after
  # that audio: Whisper does far better with the whole utterance.
  defp transcribe_turn(ears, prior, session_id) do
    result = Ears.finish(ears)
    pcm = Ears.pcm(ears)

    joined =
      with {:ok, text} <- result,
           %{id: id, pcm: before} when is_binary(pcm) <- prior,
           false <- blank?(text) do
        transcribe_joined(ears, id, before, pcm, session_id)
      else
        _ -> nil
      end

    {result, %{pcm: pcm, joined: joined}}
  end

  defp transcribe_joined(ears, id, before, pcm, session_id) do
    case Ears.finish_joined(ears, before) do
      {:ok, text} ->
        if not blank?(text), do: %{id: id, text: text, pcm: before <> pcm}

      :too_long ->
        nil

      {:error, %ProviderError{} = e} ->
        Logger.warning(
          "Session #{session_id}: the joined transcription failed with #{e.kind} " <>
            "(status #{inspect(e.status)}), so the words are appended"
        )

        nil
    end
  end

  # Speech that starts while the reply is still thinking may be noise, so the
  # reply goes on, but what the client would play or show (and how the task
  # ends) waits in `held` until the speech is transcribed.
  defp hold(s), do: %{s | held: []} |> listen() |> begin_ears()

  # Words cancel the held reply and join its user message; after a blank turn
  # or a failed transcription the reply goes on (maybe_release/1).
  defp transcribed(%{held: held} = s, result, heard) when is_list(held) do
    case result do
      {:ok, text} ->
        if blank?(text),
          do: s,
          else: transcribed(%{drop_reply(s) | pending_user: s.reply.user}, result, heard)

      {:error, %ProviderError{} = e} ->
        report(s, e)
    end
  end

  # With no client left there is nobody to reply to: the words wait as a
  # pending user message, as if the reply had been stopped while thinking.
  defp transcribed(s, result, heard) do
    with {:ok, text} <- result,
         {:ok, message, audio, s} <- save_user_text(s, text, heard) do
      s =
        %{s | pending_user: nil, user_audio: audio}
        |> notify({:caption, :user, message.content, true})

      if s.channel,
        do: start_reply(s, message),
        else: listen(%{s | pending_user: message})
    else
      :blank -> listen(s)
      {:error, %ProviderError{} = e} -> s |> report(e) |> listen()
    end
  end

  # A reply interrupted while thinking leaves its user message pending: the
  # next speech is added to it, and a blank next turn simply asks again.
  # The joined audio's transcript, when there is one, replaces the message
  # instead. Also returns the audio the saved message keeps (only audio that
  # says exactly its text) and the state: saving the user's words lifts the
  # pause on the answers waiting to be read out.
  defp save_user_text(%{pending_user: nil} = s, text, heard) do
    if blank?(text) do
      :blank
    else
      {:ok, message} = Sessions.add_message(s.session_id, %{role: "user", content: text})
      {:ok, message, heard.pcm && %{id: message.id, pcm: heard.pcm}, resume(s)}
    end
  end

  defp save_user_text(%{pending_user: %{id: id} = pending} = s, text, heard) do
    cond do
      blank?(text) ->
        {:ok, pending, s.user_audio, s}

      match?(%{id: ^id}, heard.joined) ->
        {:ok, message} = Sessions.update_message(pending, %{content: heard.joined.text})
        {:ok, message, %{id: id, pcm: heard.joined.pcm}, resume(s)}

      true ->
        content = pending.content <> " " <> text
        {:ok, message} = Sessions.update_message(pending, %{content: content})
        {:ok, message, nil, resume(s)}
    end
  end

  defp blank?(text), do: not String.match?(text, ~r/[\p{L}\p{N}]/u)

  # Everything the reply needs from the database is read here: the task may be
  # killed at any moment, and a process killed mid-query takes its database
  # connection down with it.
  #
  # `opts[:delivery]` is the search a delivery answers, and `opts[:event]`
  # its event row. It gets no tools, that search's results in full, and a
  # note with today's date. Every other request that offers search gets the
  # searches not answered yet in its note too.
  defp start_reply(s, user_message, mode \\ :voice, opts \\ []) do
    turn = s.turn + 1
    session = Sessions.get_session!(s.session_id)
    project = Projects.get_project!(session.project_id)
    settings = if mode == :voice, do: Mouth.with_keys(s.settings), else: s.settings
    delivery = opts[:delivery]
    tools = offered_tools(settings, delivery)
    offered = Enum.map(tools, & &1.name)

    today = Date.utc_today()

    note =
      cond do
        delivery -> Prompt.note(today)
        "web_search" in offered -> Prompt.note(today, running_searches(s), s.delivery.queue)
        true -> nil
      end

    ctx = %{
      server: self(),
      turn: turn,
      session_id: s.session_id,
      settings: settings,
      project: project,
      session: session,
      mode: mode,
      brain: brain_config(settings),
      offered: offered,
      full: if(delivery, do: [delivery.id], else: []),
      note: note,
      delivery: delivery
    }

    request =
      %Request{messages: history(ctx, []), effort: settings["brain"]["effort"]}
      |> put_tools(ctx, tools)

    task = Task.async(fn -> run_reply(Map.put(ctx, :request, request)) end)

    # `web`: the answer is written from web results, so its row is flagged.
    # `delivery`: the search and event row of the answer being read out.
    # `read`: the searches it read with search_details, as {id, at} (reading/2).
    # `sent`: the last sentence whose audio reached the browser.
    # `first`: the bytes and rate of its first sentence's audio sent so far.
    reply = %{
      user: user_message,
      mode: mode,
      text: [],
      fallback: "",
      sentences: %{},
      acked: MapSet.new(),
      replied: false,
      assistant: nil,
      web: delivery != nil,
      delivery: delivery && %{search: delivery, event: opts[:event]},
      read: [],
      sent: -1,
      first: nil
    }

    %{s | turn: turn, task: task, reply: reply}
  end

  # Each feature that is on offers its tools. Search counts as on only when a
  # provider is set up. The snapshot holds plaintext keys, so it isn't kept.
  defp offered_tools(_settings, %Search{}), do: []

  defp offered_tools(settings, nil) do
    memory = if settings["memory"]["enabled"], do: Tools.definitions(), else: []
    search = if Runner.offered?(Runner.snapshot(settings)), do: Tools.search(), else: []
    memory ++ search
  end

  defp save_text(s, settings, text, mode) do
    case Sessions.add_message(s.session_id, %{role: "user", content: text}) do
      {:ok, message} ->
        state = if mode == :text, do: :chatting, else: :thinking

        s =
          %{s | settings: settings, pending_user: nil}
          |> set_state(state)
          |> resume()
          |> notify({:caption, :user, text, true})
          |> start_reply(message, mode)

        {:reply, :ok, s}

      {:error, _changeset} ->
        {:reply, {:error, "Could not save your message."}, s}
    end
  end

  # `outcome` is why the reply stops, for an answer being read out
  # (end_delivery/2).
  defp stop_reply(s, outcome \\ :stopped)

  defp stop_reply(%{state: :chatting} = s, outcome),
    do: s |> drop_reply(outcome) |> set_state(:idle)

  # A held reply was still thinking, whatever the state says meanwhile. While
  # the speech is transcribed the session stays thinking: the transcript
  # decides what is asked next.
  defp stop_reply(%{held: held, reply: %{} = reply} = s, outcome) when is_list(held) do
    s = %{drop_reply(s, outcome) | pending_user: reply.user}
    if s.transcribing, do: s, else: listen(s)
  end

  defp stop_reply(%{state: state, reply: %{} = reply} = s, outcome)
       when state in [:thinking, :speaking] do
    pending = if state == :thinking, do: reply.user
    %{drop_reply(s, outcome) | pending_user: pending} |> listen()
  end

  defp stop_reply(s, _outcome), do: s

  # Ends the current reply early: the task dies, the turn id moves on, and the
  # saved assistant message is flagged when the client did not hear all of it.
  # An answer being read out ends as `outcome` says (end_delivery/2).
  defp drop_reply(s, outcome \\ :stopped)
  defp drop_reply(%{reply: nil} = s, _outcome), do: %{kill_task(s) | held: nil}

  defp drop_reply(s, outcome) do
    %{reply: reply} = s = kill_task(s)

    if reply.assistant && dropped?(reply) do
      {:ok, _} = Sessions.update_message(reply.assistant, %{interrupted: true})
    end

    s = if reply.delivery, do: end_delivery(s, outcome), else: end_reading(s, outcome)
    %{s | reply: nil, held: nil, turn: s.turn + 1}
  end

  defp dropped?(reply),
    do: not reply.replied or map_size(reply.sentences) != MapSet.size(reply.acked)

  defp kill_task(%{task: nil} = s), do: s

  defp kill_task(s) do
    Task.shutdown(s.task, :brutal_kill)
    %{s | task: nil}
  end

  defp played(%{turn: turn, reply: %{} = reply} = s, turn, idx) do
    if Map.has_key?(reply.sentences, idx) and not MapSet.member?(reply.acked, idx) do
      if s.task, do: send(s.task.pid, {:played, idx})
      acked = MapSet.put(reply.acked, idx)

      content =
        reply.sentences
        |> Enum.filter(fn {i, _text} -> MapSet.member?(acked, i) end)
        |> Enum.sort()
        |> Enum.map_join(" ", &elem(&1, 1))

      {:ok, assistant} = save_assistant(s.session_id, reply, content)
      s = if idx == 0 and reply.delivery, do: first_played(s), else: s
      maybe_finish(%{s | reply: %{reply | acked: acked, assistant: assistant}})
    else
      s
    end
  end

  defp played(s, _turn, _idx), do: s

  # The browser played the first sentence of the answer being read out: from
  # now on it counts as heard, however it ends.
  defp first_played(s), do: %{cancel_ack(s) | delivery: Delivery.acked(s.delivery)}

  # The reply's assistant row, added or updated. The update carries the flag
  # too: a later round may have read web results.
  defp save_assistant(session_id, %{assistant: nil, web: web}, content),
    do: Sessions.add_message(session_id, %{role: "assistant", content: content, web: web})

  defp save_assistant(_session_id, %{assistant: message, web: web}, content),
    do: Sessions.update_message(message, %{content: content, web: web})

  defp maybe_save_text_reply(%{reply: %{mode: :text, web: web} = reply} = s) do
    text = shown(reply)

    if text != "" do
      {:ok, _} =
        Sessions.add_message(s.session_id, %{role: "assistant", content: text, web: web})
    end

    s
  end

  defp maybe_save_text_reply(s), do: s

  # The reply task's result, or :crashed. A held reply's end waits with the
  # rest of its output (hold/1).
  defp reply_ended(%{held: held} = s, outcome) when is_list(held),
    do: %{s | held: [{:ended, outcome} | held]}

  defp reply_ended(s, {:ok, usage}),
    do: s |> maybe_save_text_reply() |> compact_if_due(usage) |> maybe_finish()

  defp reply_ended(s, {:error, %ProviderError{} = e}),
    do: s |> report(e) |> finish_failed_reply(e)

  defp reply_ended(s, :crashed),
    do: s |> notify({:error, @crashed}) |> finish_failed_reply(:crashed)

  # Once no more speech is coming in or being transcribed.
  defp maybe_release(%{held: held, ears: nil, transcribing: nil} = s) when is_list(held),
    do: release(s)

  defp maybe_release(s), do: s

  # The held reply goes on: what it sent meanwhile is handled in order.
  defp release(%{held: held} = s) do
    held
    |> Enum.reverse()
    |> Enum.reduce(%{s | held: nil}, fn
      {:ended, outcome}, s -> reply_ended(s, outcome)
      {:event, event}, s -> turn_event(event, s)
    end)
  end

  # `reason` is the provider error or :crashed. An answer being read out
  # ends as `{:failed, reason}` (end_delivery/2).
  defp finish_failed_reply(%{state: :chatting} = s, reason),
    do: s |> drop_reply({:failed, reason}) |> set_state(:idle)

  defp finish_failed_reply(s, reason), do: s |> drop_reply({:failed, reason}) |> listen()

  defp maybe_finish(%{task: nil, reply: %{mode: :text, replied: true}} = s),
    do: s |> end_reply() |> set_state(:idle)

  defp maybe_finish(%{task: nil, reply: %{replied: true} = reply} = s) do
    cond do
      map_size(reply.sentences) != MapSet.size(reply.acked) ->
        s

      reply.fallback == "" ->
        s |> end_reply() |> chain_or_listen()

      true ->
        # Replace any already-played prefix with the full, unsplit answer.
        {:ok, _} = save_assistant(s.session_id, reply, reply.fallback)
        s = s |> end_reply() |> chain_or_listen()

        Phoenix.PubSub.broadcast(
          Iexcat.PubSub,
          "session:#{s.session_id}",
          {:text_fallback, s.session_id}
        )

        s
    end
  end

  defp maybe_finish(s), do: s

  # Clears a reply that ended normally. An answer being read out was heard
  # if it said anything: a sentence, the text fallback or text. Any other
  # reply that said nothing tells the user so.
  defp end_reply(%{reply: %{delivery: nil} = reply} = s) do
    s = end_reading(s, :completed)
    s = if said?(reply), do: s, else: notify(s, {:error, @empty_reply})
    %{s | reply: nil}
  end

  defp end_reply(%{reply: reply} = s) do
    s = end_delivery(s, if(said?(reply), do: :completed, else: :empty))
    %{s | reply: nil}
  end

  defp said?(reply), do: reply.sentences != %{} or shown(reply) != ""

  # The reply's text so far, typed or for want of speech.
  defp shown(%{mode: :text, text: chunks}),
    do: chunks |> Enum.reverse() |> IO.iodata_to_binary() |> String.trim()

  defp shown(%{fallback: text}), do: text

  ## Events from the reply task

  # While the reply is held, what the client would play or show waits.
  defp turn_event(event, %{held: held} = s)
       when is_list(held) and is_tuple(event) and
              elem(event, 0) in [:caption, :audio, :sentence_done],
       do: %{s | held: [{:event, event} | held]}

  defp turn_event({:text, delta}, s) do
    Phoenix.PubSub.broadcast(
      Iexcat.PubSub,
      "session:#{s.session_id}",
      {:text_delta, s.session_id, delta}
    )

    update_in(s.reply.text, &[delta | &1])
  end

  defp turn_event({:caption, text}, s), do: notify(s, {:caption, :assistant, text, true})

  defp turn_event({:text_fallback, text}, s), do: put_in(s.reply.fallback, text)

  defp turn_event({:audio, idx, rate, pcm}, s) do
    s = if s.state == :speaking, do: s, else: set_state(s, :speaking)
    send_channel(s, {:audio, s.turn, idx, rate, pcm})
    s = if s.channel, do: put_in(s.reply.sent, idx), else: s
    audio_sent(s, idx, rate, pcm)
  end

  # The first sentence's last chunk is out: its acknowledgement is now due.
  defp turn_event({:sentence_done, idx, text}, s) do
    send_channel(s, {:sentence_done, s.turn, idx})
    s = put_in(s.reply.sentences[idx], text)
    if idx == 0 and s.reply.delivery, do: arm_ack(s), else: s
  end

  defp turn_event({:toast, text}, s), do: notify(s, {:toast, text})
  defp turn_event({:notice, text}, s), do: notify(s, {:error, text})
  defp turn_event(:replied, s), do: put_in(s.reply.replied, true)

  # Audio of the answer being read out reached the browser. The first
  # sentence's length sets the deadline for its acknowledgement.
  defp audio_sent(%{reply: %{delivery: %{}}, channel: channel} = s, idx, rate, pcm)
       when channel != nil do
    s = %{s | delivery: Delivery.audio_sent(s.delivery)}

    if idx == 0 do
      {bytes, _rate} = s.reply.first || {0, rate}
      put_in(s.reply.first, {bytes + byte_size(pcm), rate})
    else
      s
    end
  end

  defp audio_sent(s, _idx, _rate, _pcm), do: s

  ## Web searches

  # Runs a web_search call: a search for each of its queries, with no cap.
  # Returns what became of each, as {the query now being searched or nil, its
  # line of the tool result}, and the state.
  defp web_searches(s, args) do
    # A model may send a single query, as `queries` or as `query`.
    queries =
      (args["queries"] || args["query"])
      |> List.wrap()
      |> Enum.map(&Searches.clean_query/1)
      |> Enum.reject(&(&1 == ""))
      |> Enum.uniq_by(&Searches.normalize/1)

    case queries do
      [] -> {[{nil, refused("web_search needs a query.")}], s}
      queries -> Enum.map_reduce(queries, s, &web_search/2)
    end
  end

  # Starts a search for `query`, unless the same one (by Searches.normalize/1)
  # is running or ready. A failed or lost one gives way to the new search.
  defp web_search(query, s) do
    key = Searches.normalize(query)
    running = Enum.find(running_searches(s), &(Searches.normalize(&1.query) == key))
    queued = Delivery.find(s.delivery, query)

    cond do
      running ->
        {{running.query, search_text(:running, running)}, s}

      match?(%Search{status: "ready"}, queued) ->
        {{nil, search_text(:ready, queued)}, s}

      true ->
        s = if queued, do: drop_queued(s, queued), else: s
        {search, s} = start_search(s, query)
        {{search.query, search_text(:started, search)}, s}
    end
  end

  # The query is quoted as in every text the Brain reads (Prompt.quoted/1).
  defp search_text(:started, search) do
    "Search #{search.id} started in the background for #{Prompt.quoted(search.query)}. " <>
      "Its result will arrive later as an automatic notice; don't guess it now."
  end

  defp search_text(:running, search) do
    "Search #{search.id} for #{Prompt.quoted(search.query)} is already running. Its " <>
      "result will arrive later as an automatic notice."
  end

  defp search_text(:ready, search) do
    "Search #{search.id} for #{Prompt.quoted(search.query)} already finished, and the user " <>
      "hasn't heard its results yet."
  end

  defp refused(reason) do
    "web_search can't run now: #{reason} Ask the user to repeat the request in their next turn."
  end

  defp drop_queued(s, search) do
    _cancelled = Searches.cancel(search)
    %{s | delivery: Delivery.drop(s.delivery, search.id)}
  end

  # The snapshot holds plaintext keys, so only the task's closure keeps it.
  defp start_search(s, query) do
    search = Searches.start(s.session_id, query)
    snapshot = Runner.snapshot(Settings.get())
    deadline_ms = Delivery.timing().deadline_ms
    deadline = System.monotonic_time(:millisecond) + deadline_ms
    task = Task.async(fn -> Runner.run(query, snapshot, deadline) end)
    timer = Process.send_after(self(), {:search_deadline, task.ref}, deadline_ms)
    entry = %{search: search, task: task, timer: timer}
    {search, %{s | searches: Map.put(s.searches, task.ref, entry)}}
  end

  # Saves how the search ended and queues it to be read out. Once none
  # runs, the session may stop when idle again.
  defp search_ended(s, ref, result) do
    {%{search: search, timer: timer}, searches} = Map.pop!(s.searches, ref)
    Process.cancel_timer(timer)
    search = Searches.finish(search, result)
    s = %{s | searches: searches, delivery: Delivery.push(s.delivery, search)}
    s = if searches == %{}, do: schedule_idle(s), else: s
    arm_gap(s)
  end

  # A × on a running search: its task dies, with any result it had, and so
  # does its deadline.
  defp cancel_running(s, {ref, %{search: search, task: task, timer: timer}}) do
    _result = Task.shutdown(task, :brutal_kill)
    Process.cancel_timer(timer)
    s = %{s | searches: Map.delete(s.searches, ref)}
    s = if s.searches == %{}, do: schedule_idle(s), else: s
    _cancelled = Searches.cancel(search)
    s
  end

  # Oldest first.
  defp running_searches(s),
    do: s.searches |> Map.values() |> Enum.map(& &1.search) |> Enum.sort_by(& &1.id)

  # The searches a search_details call names, each once. A model may send a
  # single number, as `ids` or as `id`.
  defp search_numbers(args) do
    (args["ids"] || args["id"])
    |> List.wrap()
    |> Enum.map(&search_number/1)
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
  end

  # One of them, or nil. The model may send it as a string or as a whole
  # float. One out of range is nil too, so it never reaches the database.
  defp search_number(n) when is_integer(n) and n >= 1 and n <= @max_search_id, do: n
  defp search_number(f) when is_float(f) and f == trunc(f), do: search_number(trunc(f))

  defp search_number(text) when is_binary(text) do
    case Integer.parse(String.trim(text)) do
      {n, ""} -> search_number(n)
      _other -> nil
    end
  end

  defp search_number(_other), do: nil

  # The result of search_details: a part for each of these searches. Returns
  # it with the ids of the searches whose results it holds (web content), and
  # of all those it tells about, their failures included.
  defp search_details(_s, []), do: {"search_details needs a search number.", [], []}

  defp search_details(s, ids) do
    max = div(@max_details, length(ids))
    parts = for id <- ids, do: {id, details(s, id, max)}
    text = Enum.map_join(parts, "\n\n", fn {_id, {_kind, text}} -> text end)

    {text, for({id, {:results, _text}} <- parts, do: id),
     for({id, {kind, _text}} <- parts, kind != :none, do: id)}
  end

  # A search with results gives them, marked as untrusted web content
  # (Prompt.results/3), even one whose answer couldn't be read out. Only a
  # search without results gives its failure text: a failed or lost one,
  # heard or not, keeps it in `error`.
  defp details(s, id, max) do
    case Searches.get(s.session_id, id) do
      nil ->
        {:none, "There is no search #{id} in this conversation."}

      %Search{status: "running"} ->
        {:none, "Search #{id} is still running."}

      %Search{status: "cancelled"} ->
        {:none, "Search #{id} was cancelled."}

      %Search{query: query, digest: digest} when is_binary(digest) ->
        {:results, Prompt.results(id, query, String.slice(digest, 0, max))}

      %Search{query: query, error: error} when is_binary(error) ->
        {:failure, "Search #{id} (#{Prompt.quoted(query)}) failed. #{error}"}
    end
  end

  # The reply read these searches. They keep waiting until it is heard, so it
  # remembers each with where it was: only its next sentence and what comes
  # after, or text it adds to what it shows, may tell about it. A held reply's
  # sentences count although they still wait.
  defp reading(%{reply: reply} = s, ids) do
    held = for {:event, event} <- s.held || [], elem(event, 0) != :caption, do: elem(event, 1)
    next = Enum.max([reply.sent | Map.keys(reply.sentences)] ++ held) + 1
    at = %{next: next, shown: shown(reply)}
    put_in(s.reply.read, for(id <- ids, do: {id, at}) ++ reply.read)
  end

  # The reply ended. The waiting searches it told about leave the queue. One
  # that the user removed meanwhile is no longer in it.
  defp end_reading(%{reply: reply} = s, outcome) do
    ids = for {id, at} <- reply.read, told?(reply, at, outcome), do: id
    told = Enum.filter(s.delivery.queue, &(&1.id in ids))
    Enum.each(told, &Searches.delivered/1)
    %{s | delivery: Enum.reduce(told, s.delivery, &Delivery.drop(&2, &1.id))}
  end

  # Whether something the reply said after `at` was heard, by the rules for an
  # answer being read out (Delivery.finish/3). A typed one must be complete.
  defp told?(reply, at, outcome) do
    case outcome do
      :completed -> map_size(reply.sentences) > at.next or shown(reply) != at.shown
      :stopped -> reply.sent >= at.next
      _cut_off -> Enum.any?(reply.acked, &(&1 >= at.next))
    end
  end

  ## Reading answers out

  # Cancels the quiet gap before the next answer, and arms it again while
  # the gate is open: every state change and every turn_start come here.
  defp arm_gap(s) do
    s = cancel_gap(s)

    if quiet?(s) do
      ref = make_ref()
      timer = Process.send_after(self(), {:delivery_gap, ref}, Delivery.timing().gap_ms)
      %{s | gap: {timer, ref}}
    else
      s
    end
  end

  defp cancel_gap(%{gap: nil} = s), do: s

  defp cancel_gap(%{gap: {timer, _ref}} = s) do
    Process.cancel_timer(timer)
    %{s | gap: nil}
  end

  # The gate: continuous voice, listening on an attached channel, nothing
  # running, held, being said or waiting for an answer, and an answer waiting.
  defp quiet?(s) do
    s.delivery.voice and s.state == :listening and s.channel != nil and
      Enum.all?(
        [s.reply, s.task, s.transcribing, s.held, s.compaction, s.ears, s.pending_user],
        &is_nil/1
      ) and Delivery.waiting?(s.delivery)
  end

  # A reply, a transcription, a held reply or a turn of the Ears is running.
  defp busy?(s), do: Enum.any?([s.reply, s.task, s.transcribing, s.held, s.ears], &(&1 != nil))

  # Whether search `id` is the answer being read out.
  defp reading?(%{reply: %{delivery: %{search: %{id: id}}}}, id), do: true
  defp reading?(_s, _id), do: false

  defp voice(s, on), do: %{s | delivery: Delivery.voice(s.delivery, on)}

  # The user's words were saved, so the answers paused after a stop go on.
  defp resume(s), do: arm_gap(%{s | delivery: Delivery.resume(s.delivery)})

  # Reads out the next waiting answer, or the one clicked (`id`). Its row is
  # read again first: one dropped meanwhile (cancelled elsewhere) is skipped.
  # The answer is a reply with no user message, after the event row.
  defp start_delivery(s, mode, id \\ nil) do
    {queued, delivery} = if id, do: Delivery.take(s.delivery, id), else: Delivery.next(s.delivery)
    s = %{s | delivery: delivery}

    case Searches.get(s.session_id, queued.id) do
      %Search{status: status} = search when status in ~w(ready failed lost) ->
        # An answer the user clicked takes a stopped question's place, as a
        # typed message does: words joined to it would come before the answer.
        s = %{s | settings: Settings.get(), pending_user: nil}
        {:ok, event} = Sessions.add_message(s.session_id, event_attrs(search))

        s
        |> set_state(if(mode == :text, do: :chatting, else: :thinking))
        |> start_reply(nil, mode, delivery: search, event: event)

      _gone ->
        arm_gap(%{s | delivery: Delivery.skip(s.delivery)})
    end
  end

  # How a spoken reply ends once it was played. After a push-to-talk reply,
  # the waiting answers are read out one after another straight away, while
  # the browser's speaker is still open: with no quiet gap, no voice flag,
  # and no wait for a compaction. An answer whose search was dropped
  # meanwhile is skipped. After the last one, listen/1 goes idle.
  defp chain_or_listen(%{one_shot: true} = s) do
    if Delivery.waiting?(s.delivery) do
      s = start_delivery(s, :voice)
      if s.reply, do: s, else: chain_or_listen(s)
    else
      listen(s)
    end
  end

  defp chain_or_listen(s), do: listen(s)

  # The row that brings a finished search into the history: its results, or
  # its failure text.
  defp event_attrs(search) do
    %{
      role: "event",
      tool_name: "web_search",
      tool_args: %{
        "query" => search.query,
        "search_id" => search.id,
        "failed" => search.error != nil
      },
      content: search.error || search.digest
    }
  end

  # Ends the answer being read out as `outcome` decides (Delivery.finish/3):
  # heard, back at the front of the queue, or cancelled. An empty answer
  # counts as a Brain error against its search first, and so do a failed
  # Brain call and a crashed reply, unless the first sentence was played
  # (Delivery.heard?/1, the rule finish/3 applies): that answer was heard,
  # so it is delivered, with its results. A failed Mouth never counts.
  defp end_delivery(%{reply: %{delivery: %{search: search, event: event}}} = s, outcome) do
    heard = Delivery.heard?(s.delivery)

    {outcome, latest} =
      case outcome do
        {:failed, %ProviderError{provider: provider}} when provider != :brain -> {:failed, search}
        {:failed, _brain_or_crash} when heard -> {:failed, search}
        {:failed, _brain_or_crash} -> {:failed, Searches.brain_error(search)}
        :empty -> {:empty, Searches.brain_error(search)}
        outcome -> {outcome, search}
      end

    {result, latest, delivery} = Delivery.finish(s.delivery, outcome, latest)

    case result do
      :delivered ->
        _delivered = Searches.delivered(latest)

      :unheard ->
        :ok = Sessions.delete_message(event)

      :cancelled ->
        :ok = Sessions.delete_message(event)
        _cancelled = Searches.cancel(latest)
    end

    %{cancel_ack(s) | delivery: delivery}
  end

  # The deadline for the played acknowledgement of the answer's first
  # sentence: the length of its audio plus a margin, or the margin alone
  # when none of its audio reached the browser.
  defp arm_ack(s) do
    s = cancel_ack(s)

    ms =
      case s.reply.first do
        {bytes, rate} -> Delivery.ack_timeout_ms(bytes, rate)
        nil -> Delivery.timing().ack_margin_ms
      end

    %{s | ack: {Process.send_after(self(), {:ack_timeout, s.turn}, ms), s.turn}}
  end

  defp cancel_ack(%{ack: nil} = s), do: s

  defp cancel_ack(%{ack: {timer, _turn}} = s) do
    Process.cancel_timer(timer)
    %{s | ack: nil}
  end

  ## Output

  defp listen(%{one_shot: true} = s), do: set_state(s, :idle)
  defp listen(%{channel: nil} = s), do: set_state(s, :idle)
  defp listen(s), do: set_state(s, :listening)

  defp set_state(s, state) do
    %{s | state: state, one_shot: s.one_shot and state != :idle}
    |> keep_user_audio()
    |> notify({:state, state})
    |> schedule_idle()
    |> arm_gap()
  end

  # Speech may join a voice message only while it is pending or its reply
  # has not spoken yet; after that its audio is dropped.
  defp keep_user_audio(%{user_audio: %{id: id}, pending_user: %{id: id}} = s), do: s

  defp keep_user_audio(%{user_audio: %{id: id}, reply: %{user: %{id: id}}, state: state} = s)
       when state != :speaking,
       do: s

  defp keep_user_audio(s), do: %{s | user_audio: nil}

  defp report(s, %ProviderError{} = e) do
    Logger.warning(
      "Session #{s.session_id}: #{e.provider} failed with #{e.kind} (status #{inspect(e.status)})"
    )

    notify(s, {:error, ProviderError.message(e)})
  end

  defp notify(s, event) do
    send_channel(s, event)

    if elem(event, 0) in [:state, :caption, :toast],
      do: Phoenix.PubSub.broadcast(Iexcat.PubSub, "session:#{s.session_id}", event)

    s
  end

  defp broadcast_state(s) do
    Phoenix.PubSub.broadcast(Iexcat.PubSub, "session:#{s.session_id}", {:state, s.state})
    s
  end

  defp send_channel(%{channel: nil}, _event), do: :ok
  defp send_channel(%{channel: pid}, event), do: send(pid, {:session_event, event})

  defp schedule_idle(s) do
    case {unattended?(s), s.idle_timer} do
      {true, nil} ->
        ref = make_ref()
        %{s | idle_timer: {Process.send_after(self(), {:idle_timeout, ref}, @idle_ms), ref}}

      {false, {timer, _ref}} ->
        Process.cancel_timer(timer)
        %{s | idle_timer: nil}

      _ ->
        s
    end
  end

  defp unattended?(s), do: s.channel == nil or s.state == :idle

  # Only the exception type: crash values can hold settings or keys.
  defp crash_kind({%{__exception__: true, __struct__: module}, _stack}), do: inspect(module)
  defp crash_kind(_reason), do: "exit"

  ## The reply task (one per turn, killed on interrupt)

  defp run_reply(%{mode: :text} = ctx), do: generate_reply(ctx)

  defp run_reply(ctx) do
    with {:ok, settings} <- Mouth.resolve_voice(ctx.settings) do
      ctx = Map.merge(ctx, %{settings: settings, max: Mouth.max_chars(settings)})
      Process.put(@speech, %{buf: "", idx: 0, acked: 0, text_only: false, voice: settings})
      generate_reply(ctx)
    end
  catch
    {:mouth_error, %ProviderError{} = e} -> {:error, e}
  end

  # The reply loop's flags, kept across its retries: whether it compacted,
  # the tool rounds run so far, the text each round streamed (newest first),
  # the searches it read with search_details, and whether it has read web
  # results: a round called search_details, or it is a delivery, which reads
  # them before it writes anything.
  defp generate_reply(ctx) do
    flags = %{compacted: false, rounds: 0, said: [], read: [], web_round: ctx.delivery != nil}

    with {:ok, usage, ctx} <- converse(ctx, ctx.request, flags) do
      send(ctx.server, {:turn, ctx.turn, :replied})
      {:ok, usage}
    end
  end

  # One Brain call. Its tool calls run and feed a continuation, for up to
  # @max_rounds rounds, unless they only started or joined searches: then
  # the reply ends with that round (acknowledgement/3). The next round's calls
  # are refused, so that the Brain still answers.
  defp converse(ctx, request, flags) do
    case Brain.stream(ctx.brain, request, &brain_event(ctx, &1)) do
      {:ok, %{tool_calls: [_ | _] = calls} = result} when flags.rounds <= @max_rounds ->
        said = [result.text | flags.said]
        end_round(ctx, said)
        {results, ran} = calls |> Enum.map(&run_tool(ctx, request, flags, &1)) |> Enum.unzip()

        case acknowledgement(result.text, calls, ran) do
          nil ->
            # A typed answer goes on on a new line, as the text fallback does.
            if ctx.mode == :text and String.trim(result.text) != "",
              do: brain_event(ctx, {:text, "\n"})

            assistant = %{role: :assistant, content: result.text, tool_calls: calls}
            request = %{request | messages: request.messages ++ [assistant | results]}
            converse(ctx, request, next_round(flags, calls, ran, said))

          :streamed ->
            {:ok, result.usage, ctx}

          {:say, say} ->
            brain_event(ctx, {:text, say})
            end_round(ctx, [say | said])
            {:ok, result.usage, ctx}
        end

      {:ok, result} ->
        end_round(ctx, [result.text | flags.said])
        {:ok, result.usage, ctx}

      {:error, %ProviderError{kind: :tools_unsupported}}
      when request.tools != [] and flags.rounds == 0 ->
        ctx = turn_off_features(ctx, request.tools)
        request = put_tools(%{request | messages: history(ctx, flags.read)}, ctx, [])
        converse(ctx, request, flags)

      {:error, %ProviderError{kind: :context_length}} when not flags.compacted ->
        session = Sessions.get_session!(ctx.session_id)

        with {:ok, _summary} <- Compactor.compact(session, ctx.project, ctx.settings, ctx.brain) do
          ctx = %{ctx | session: Sessions.get_session!(ctx.session_id)}
          request = put_tools(%{request | messages: history(ctx, flags.read)}, ctx, request.tools)
          converse(ctx, request, %{flags | compacted: true})
        end

      # A Brain that returned tool calls in this reply supports tools, so a
      # later complaint about them turns nothing off.
      {:error, %ProviderError{kind: :tools_unsupported} = e} ->
        {:error, %{e | kind: :bad_request}}

      {:error, _} = error ->
        error
    end
  end

  # The flags for the round after one whose calls ran. A search_details call
  # makes every later round of the reply a web round (run_tool/4), and the
  # searches it read are sent in full when the history is rebuilt.
  defp next_round(flags, calls, ran, said) do
    read = Enum.flat_map(ran, & &1.read)

    %{
      flags
      | rounds: flags.rounds + 1,
        said: said,
        read: Enum.uniq(flags.read ++ read),
        web_round: flags.web_round or Enum.any?(calls, &(&1.name == "search_details"))
    }
  end

  # A round's text is complete, so the rest of it is spoken. `said` is each
  # round's text, newest first: without speech, all of it so far becomes the
  # text fallback, which is shown once the reply ends.
  defp end_round(%{mode: :text}, _said), do: :ok

  defp end_round(ctx, said) do
    speech = Process.get(@speech)
    Process.put(@speech, %{speech | buf: ""})
    Enum.each(Sentences.flush(speech.buf, ctx.max), &speak(ctx, &1))

    if Process.get(@speech).text_only do
      text =
        said
        |> Enum.reverse()
        |> Enum.map(&String.trim/1)
        |> Enum.reject(&(&1 == ""))
        |> Enum.join("\n")

      send(ctx.server, {:turn, ctx.turn, {:text_fallback, text}})
    end
  end

  # The one-round shortcut. When every call only started searches or joined
  # running ones, the text the round streamed acknowledged them, or else the
  # first usable `say` does: `:streamed` or `{:say, say}`. Nil when the
  # reply goes on, so the Brain writes the acknowledgement or uses what the
  # calls returned.
  defp acknowledgement(text, calls, ran) do
    cond do
      not Enum.all?(ran, & &1.searching) -> nil
      String.trim(text) != "" -> :streamed
      say = Enum.find_value(calls, &usable_say/1) -> {:say, say}
      true -> nil
    end
  end

  # The model may send a say that isn't a string; only a string is trimmed.
  defp usable_say(%{arguments: %{"say" => say}}) when is_binary(say) do
    case String.trim(say) do
      "" -> nil
      say -> String.slice(say, 0, @max_say)
    end
  end

  defp usable_say(_call), do: nil

  # The Brain refused the tools: each feature whose tools the request offered
  # is turned off, in Settings and for the rest of this reply, so a compaction
  # in a later context-length retry offers no save_memory either.
  defp turn_off_features(ctx, tools) do
    names = Enum.map(tools, & &1.name)

    features =
      for {key, label, feature_tools} <- [
            {"memory", "memory saving", Tools.definitions()},
            {"search", "web search", Tools.search()}
          ],
          Enum.any?(feature_tools, &(&1.name in names)),
          do: {key, label}

    :ok = Settings.put_many(for {key, _label} <- features, do: {[key, "enabled"], false})
    labels = Enum.map_join(features, " and ", &elem(&1, 1))
    notice = "Your Brain model doesn't support tools, so I turned off #{labels}."
    send(ctx.server, {:turn, ctx.turn, {:notice, notice}})

    Enum.reduce(features, %{ctx | offered: []}, fn {key, _label}, ctx ->
      put_in(ctx.settings[key]["enabled"], false)
    end)
  end

  # The request's history, read from the database: rows of tools it doesn't
  # offer go as plain text, and the searches it answers or read go in full.
  # A delivery's note goes in its notice, ahead of the results, so the
  # untrusted results end the message.
  defp history(ctx, read) do
    opts = [offered: ctx.offered, full: ctx.full ++ read, note: ctx.delivery && ctx.note]
    Prompt.messages(ctx.session.id, opts)
  end

  # The system prompt's rules always match the tools the request sends. The
  # note ends it, except a delivery's (history/2).
  defp put_tools(request, ctx, tools) do
    delivery = ctx.delivery != nil
    note = if delivery, do: nil, else: ctx.note
    opts = [tools: Enum.map(tools, & &1.name), delivery: delivery, note: note]
    %{request | tools: tools, system: Prompt.system(ctx.project, ctx.session, ctx.mode, opts)}
  end

  defp brain_event(%{mode: :text} = ctx, {:text, delta}),
    do: send(ctx.server, {:turn, ctx.turn, {:text, delta}})

  defp brain_event(ctx, {:text, delta}) do
    speech = Process.get(@speech)

    unless speech.text_only do
      {sentences, rest} = Sentences.split(speech.buf <> delta, ctx.max)
      Process.put(@speech, %{speech | buf: rest})
      Enum.each(sentences, &speak(ctx, &1))
    end
  end

  defp brain_event(_ctx, _event), do: :ok

  defp speak(ctx, text) do
    speech = Process.get(@speech)
    tell = fn event -> send(ctx.server, {:turn, ctx.turn, event}) end

    unless speech.text_only do
      idx = speech.idx
      acked = await_playback(idx, speech.acked)
      tell.({:caption, text})

      on_audio = fn rate, pcm -> tell.({:audio, idx, rate, pcm}) end
      primary = ctx.settings["mouth"]["provider"]

      case Mouth.speak_piece(speech.voice, text, on_audio) do
        {:ok, voice} ->
          tell.({:sentence_done, idx, text})
          Process.put(@speech, %{speech | voice: voice, idx: idx + 1, acked: acked})

        {:error, %ProviderError{provider: :groq, kind: :terms_required}} ->
          Process.put(@speech, %{speech | text_only: true, buf: ""})

        {:error, %ProviderError{provider: :elevenlabs} = e} when primary == "groq" ->
          Logger.warning("Session #{ctx.session_id}: speech fallback unavailable (#{e.kind})")
          Process.put(@speech, %{speech | text_only: true, buf: ""})

        {:error, e} ->
          throw({:mouth_error, e})
      end
    end
  end

  # Blocks until fewer than @ahead spoken sentences are waiting to be played.
  defp await_playback(idx, acked) when idx - acked < @ahead, do: acked

  defp await_playback(idx, acked) do
    receive do
      {:played, _idx} -> await_playback(idx, acked + 1)
    end
  end

  # Runs one call. Returns its result for the Brain and what it did:
  # `searching`, whether it only started searches or joined running ones, and
  # `read`, the searches whose results a search_details call read. A tool the
  # request doesn't send is refused, since its feature may be off, and so is
  # every call after the last round. After a web round, nothing a web page
  # could ask for runs: calls of the round that read the results were written
  # before them, so they do.
  defp run_tool(ctx, request, flags, call) do
    cond do
      not Enum.any?(request.tools, &(&1.name == call.name)) ->
        ran_here(ctx, saved_call(call, flags), "There is no tool called #{call.name}.", nil)

      flags.rounds == @max_rounds ->
        content =
          "No more tool calls can run in this reply. Answer with what you have, and say what " <>
            "is left to do."

        ran_here(ctx, saved_call(call, flags), content, nil)

      flags.web_round and call.name in @after_web ->
        content =
          "#{call.name} can't run in this reply because it read web results. Ask the user " <>
            "to repeat the request in their next turn."

        ran_here(ctx, saved_call(call, flags), content, nil)

      # The session starts the search, since this task may be killed at any
      # moment, and saves the tool row itself.
      call.name == "web_search" ->
        {:ok, content, searching} =
          GenServer.call(ctx.server, {:web_search, ctx.turn, call}, @call_timeout)

        {tool_result(call, content), %{searching: searching, read: []}}

      # Likewise, the session reads the searches and saves the tool row.
      call.name == "search_details" ->
        {:ok, content, read} =
          GenServer.call(ctx.server, {:search_details, ctx.turn, call}, @call_timeout)

        {tool_result(call, content), %{searching: false, read: read}}

      true ->
        case Tools.run(ctx.project, call.name, call.arguments) do
          {:ok, content, toast} -> ran_here(ctx, call, content, toast)
          {:error, reason} -> ran_here(ctx, call, reason, nil)
        end
    end
  end

  # A refused call as its row is saved. After a web round, and in a
  # delivery, the model wrote its arguments from web results, so the row
  # keeps none of them: the compactor, which runs with nobody present,
  # prints a tool row's arguments. The next request of this reply still
  # carries them; a history rebuilt from the database doesn't.
  defp saved_call(call, %{web_round: true}), do: %{call | arguments: %{}}
  defp saved_call(call, _flags), do: call

  # A call answered in this task: the session saves its row and shows its
  # toast. Argument keys starting with "_" are iexcat's own marks on a row
  # (Prompt drops them on replay), so the model's are left out.
  defp ran_here(ctx, call, content, toast) do
    message = %{
      role: "tool",
      tool_name: call.name,
      tool_args: Map.reject(call.arguments, fn {key, _value} -> match?("_" <> _, key) end),
      tool_call_id: call.id,
      content: content
    }

    send(ctx.server, {:turn, ctx.turn, {:tool_message, message}})
    if toast, do: send(ctx.server, {:turn, ctx.turn, {:toast, toast}})
    {tool_result(call, content), %{searching: false, read: []}}
  end

  defp tool_result(call, content),
    do: %{role: :tool, tool_call_id: call.id, name: call.name, content: content}

  ## Compaction after a reply (one at a time, never killed by a new turn)

  defp compact_if_due(%{compaction: nil} = s, usage) do
    if Compactor.due?(usage.input_tokens, s.settings) do
      session_id = s.session_id
      %{s | compaction: Task.async(fn -> compact(session_id) end)}
    else
      s
    end
  end

  defp compact_if_due(s, _usage), do: s

  defp compact(session_id) do
    settings = Settings.get()
    session = Sessions.get_session!(session_id)
    project = Projects.get_project!(session.project_id)

    case Compactor.compact(session, project, settings, brain_config(settings)) do
      {:ok, _summary} ->
        :ok

      {:error, e} ->
        Logger.warning("Session #{session_id}: compaction failed with #{e.kind}")
        :ok
    end
  end

  defp brain_config(settings) do
    brain = settings["brain"]

    %{
      format: brain["format"],
      base_url: brain["base_url"] || "",
      api_keys: Settings.keys("brain"),
      model: brain["model"]
    }
  end
end
