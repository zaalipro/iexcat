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
  attached, or paused.
  """

  use GenServer, restart: :transient

  require Logger

  alias Iexcat.{Brain, Projects, ProviderError, Sessions, Settings}
  alias Iexcat.Brain.Request
  alias Iexcat.Voice.{Compactor, Ears, Mouth, Prompt, Sentences, SessionSupervisor, Tools}

  @registry Iexcat.Voice.Registry
  @idle_ms :timer.minutes(10)
  # Sentences the Mouth may synthesize beyond the last one the client played.
  @ahead 2
  # The server never blocks on a provider: transcription runs in a task.
  @call_timeout 15_000
  @speech {__MODULE__, :speech}
  @crashed "Something went wrong with that reply. Try again."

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
    deferred: [],
    one_shot: false,
    state: :idle
  ]

  ## API

  def start_link(session_id),
    do:
      GenServer.start_link(__MODULE__, session_id,
        name: {:via, Registry, {@registry, session_id}}
      )

  @spec ensure_started(integer()) :: {:ok, pid()} | {:error, term()}
  def ensure_started(session_id) do
    case Registry.lookup(@registry, session_id) do
      [{pid, _}] ->
        {:ok, pid}

      [] ->
        case SessionSupervisor.start_session(session_id) do
          {:ok, pid} -> {:ok, pid}
          {:error, {:already_started, pid}} -> {:ok, pid}
          error -> error
        end
    end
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

  ## Server

  @impl true
  def init(session_id) do
    Process.flag(:trap_exit, true)
    # Seconds since the epoch: turn ids keep growing across restarts, so a
    # client never takes a new turn for a stale one.
    {:ok, schedule_idle(%__MODULE__{session_id: session_id, turn: System.os_time(:second)})}
  end

  # Every attach also broadcasts the state: a page that just (re)mounted
  # shows idle until it hears otherwise.
  @impl true
  def handle_call({:attach, pid}, _from, %{channel: pid} = s),
    do: {:reply, %{state: s.state, turn: s.turn}, broadcast_state(s)}

  def handle_call({:attach, pid}, _from, s) do
    if s.channel do
      Process.demonitor(s.channel_ref, [:flush])
      send(s.channel, {:session_event, :taken_over})
    end

    # A new channel cannot receive the previous keyboard's release event.
    s = if s.one_shot, do: handle_client(:pause, %{s | channel: nil}), else: s

    s =
      %{s | channel: pid, channel_ref: Process.monitor(pid), deferred: []}
      |> stop_reply()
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

  def handle_info({:DOWN, ref, :process, _pid, reason}, %{transcribing: %Task{ref: ref}} = s) do
    Logger.error("Session #{s.session_id}: transcription crashed (#{crash_kind(reason)})")
    s = %{s | transcribing: nil, deferred: []} |> notify({:error, @crashed})
    {:noreply, if(is_list(s.held), do: release(s), else: listen(s))}
  end

  def handle_info({ref, :ok}, %{compaction: %Task{ref: ref}} = s) do
    Process.demonitor(ref, [:flush])
    {:noreply, %{s | compaction: nil}}
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, %{compaction: %Task{ref: ref}} = s) do
    Logger.error("Session #{s.session_id}: compaction crashed (#{crash_kind(reason)})")
    {:noreply, %{s | compaction: nil}}
  end

  # Nobody is listening any more: the session is idle until a client starts
  # it again (the voice client does so itself when it rejoins after a drop).
  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{channel_ref: ref} = s) do
    s =
      %{s | channel: nil, channel_ref: nil, deferred: []}
      |> stop_reply()
      |> cancel_ears()
      |> set_state(:idle)

    {:noreply, s}
  end

  def handle_info({:ears_partial, text}, %{ears: ears} = s) when ears != nil,
    do: {:noreply, notify(s, {:caption, :user, text, false})}

  def handle_info({:idle_timeout, ref}, %{idle_timer: {_timer, ref}} = s) do
    if unattended?(s), do: {:stop, :normal, s}, else: {:noreply, %{s | idle_timer: nil}}
  end

  # Exits of finished tasks, stale monitors and timers, late partials.
  def handle_info(_other, s), do: {:noreply, s}

  @impl true
  def terminate(_reason, s) do
    s |> kill_task() |> cancel_ears()
    :ok
  end

  ## Client events

  # Stop must win over queued audio, even when transcription is waiting on a provider.
  defp handle_client(:pause, s) do
    if s.transcribing, do: Task.shutdown(s.transcribing, :brutal_kill)
    %{s | transcribing: nil, deferred: []} |> stop_reply() |> cancel_ears() |> set_state(:idle)
  end

  defp handle_client(event, %{transcribing: %Task{}} = s),
    do: %{s | deferred: [event | s.deferred]}

  defp handle_client(event, s), do: client_event(event, s)

  defp client_event(:start, %{state: :idle} = s), do: listen(s)
  defp client_event(:start, s), do: s

  defp client_event(:ptt_start, %{state: state} = s) when state in [:idle, :listening] do
    s |> cancel_ears() |> begin_ears() |> Map.put(:one_shot, true) |> set_state(:listening)
  end

  defp client_event(:ptt_start, s), do: s
  defp client_event(:turn_start, %{state: :idle} = s), do: s
  defp client_event(:turn_start, %{one_shot: true} = s), do: s

  defp client_event(:turn_start, %{ears: nil, state: :thinking, reply: %{}, held: nil} = s),
    do: hold(s)

  # More speech before the held reply may go on: it stays held.
  defp client_event(:turn_start, %{ears: nil, held: held} = s) when is_list(held),
    do: s |> listen() |> begin_ears()

  defp client_event(:turn_start, %{ears: nil} = s), do: s |> stop_reply() |> begin_ears()
  defp client_event(:turn_start, s), do: s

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
         {:ok, message, audio} <- save_user_text(s, text, heard) do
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
  # instead. Also returns the audio the saved message keeps: only audio that
  # says exactly its text.
  defp save_user_text(%{pending_user: nil} = s, text, heard) do
    if blank?(text) do
      :blank
    else
      {:ok, message} = Sessions.add_message(s.session_id, %{role: "user", content: text})
      {:ok, message, heard.pcm && %{id: message.id, pcm: heard.pcm}}
    end
  end

  defp save_user_text(%{pending_user: %{id: id} = pending} = s, text, heard) do
    cond do
      blank?(text) ->
        {:ok, pending, s.user_audio}

      match?(%{id: ^id}, heard.joined) ->
        {:ok, message} = Sessions.update_message(pending, %{content: heard.joined.text})
        {:ok, message, %{id: id, pcm: heard.joined.pcm}}

      true ->
        content = pending.content <> " " <> text
        {:ok, message} = Sessions.update_message(pending, %{content: content})
        {:ok, message, nil}
    end
  end

  defp blank?(text), do: not String.match?(text, ~r/[\p{L}\p{N}]/u)

  # Everything the reply needs from the database is read here: the task may be
  # killed at any moment, and a process killed mid-query takes its database
  # connection down with it.
  defp start_reply(s, user_message, mode \\ :voice) do
    turn = s.turn + 1
    session = Sessions.get_session!(s.session_id)
    project = Projects.get_project!(session.project_id)
    settings = if mode == :voice, do: Mouth.with_keys(s.settings), else: s.settings
    tools = if settings["memory"]["enabled"], do: Tools.definitions(), else: []

    ctx = %{
      server: self(),
      turn: turn,
      session_id: s.session_id,
      settings: settings,
      project: project,
      session: session,
      mode: mode,
      brain: brain_config(settings)
    }

    request =
      %Request{messages: Prompt.messages(session.id), effort: settings["brain"]["effort"]}
      |> put_tools(ctx, tools)

    task = Task.async(fn -> run_reply(Map.put(ctx, :request, request)) end)

    reply = %{
      user: user_message,
      mode: mode,
      text: [],
      fallback: nil,
      sentences: %{},
      acked: MapSet.new(),
      replied: false,
      assistant: nil
    }

    %{s | turn: turn, task: task, reply: reply}
  end

  defp save_text(s, settings, text, mode) do
    case Sessions.add_message(s.session_id, %{role: "user", content: text}) do
      {:ok, message} ->
        state = if mode == :text, do: :chatting, else: :thinking

        s =
          %{s | settings: settings, pending_user: nil}
          |> set_state(state)
          |> notify({:caption, :user, text, true})
          |> start_reply(message, mode)

        {:reply, :ok, s}

      {:error, _changeset} ->
        {:reply, {:error, "Could not save your message."}, s}
    end
  end

  defp stop_reply(%{state: :chatting} = s), do: s |> drop_reply() |> set_state(:idle)

  # A held reply was still thinking, whatever the state says meanwhile. While
  # the speech is transcribed the session stays thinking: the transcript
  # decides what is asked next.
  defp stop_reply(%{held: held, reply: %{} = reply} = s) when is_list(held) do
    s = %{drop_reply(s) | pending_user: reply.user}
    if s.transcribing, do: s, else: listen(s)
  end

  defp stop_reply(%{state: state, reply: %{} = reply} = s) when state in [:thinking, :speaking] do
    pending = if state == :thinking, do: reply.user
    %{drop_reply(s) | pending_user: pending} |> listen()
  end

  defp stop_reply(s), do: s

  # Ends the current reply early: the task dies, the turn id moves on, and the
  # saved assistant message is flagged when the client did not hear all of it.
  defp drop_reply(%{reply: nil} = s), do: %{kill_task(s) | held: nil}

  defp drop_reply(s) do
    %{reply: reply} = s = kill_task(s)

    if reply.assistant && dropped?(reply) do
      {:ok, _} = Sessions.update_message(reply.assistant, %{interrupted: true})
    end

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

      {:ok, assistant} = save_assistant(s.session_id, reply.assistant, content)
      maybe_finish(%{s | reply: %{reply | acked: acked, assistant: assistant}})
    else
      s
    end
  end

  defp played(s, _turn, _idx), do: s

  defp save_assistant(session_id, nil, content),
    do: Sessions.add_message(session_id, %{role: "assistant", content: content})

  defp save_assistant(_session_id, message, content),
    do: Sessions.update_message(message, %{content: content})

  defp maybe_save_text_reply(%{reply: %{mode: :text, text: chunks}} = s) do
    text = chunks |> Enum.reverse() |> IO.iodata_to_binary() |> String.trim()

    if text != "" do
      {:ok, _} = Sessions.add_message(s.session_id, %{role: "assistant", content: text})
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

  defp reply_ended(s, {:error, %ProviderError{} = e}), do: s |> report(e) |> finish_failed_reply()
  defp reply_ended(s, :crashed), do: s |> notify({:error, @crashed}) |> finish_failed_reply()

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

  defp finish_failed_reply(%{state: :chatting} = s), do: s |> drop_reply() |> set_state(:idle)
  defp finish_failed_reply(s), do: s |> drop_reply() |> listen()

  defp maybe_finish(%{task: nil, reply: %{mode: :text, replied: true}} = s),
    do: set_state(%{s | reply: nil}, :idle)

  defp maybe_finish(%{task: nil, reply: %{replied: true} = reply} = s) do
    cond do
      map_size(reply.sentences) != MapSet.size(reply.acked) ->
        s

      reply.fallback == nil ->
        listen(%{s | reply: nil})

      true ->
        # Replace any already-played prefix with the full, unsplit answer.
        {:ok, _} = save_assistant(s.session_id, reply.assistant, reply.fallback)
        s = listen(%{s | reply: nil})

        Phoenix.PubSub.broadcast(
          Iexcat.PubSub,
          "session:#{s.session_id}",
          {:text_fallback, s.session_id}
        )

        s
    end
  end

  defp maybe_finish(s), do: s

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
    s
  end

  defp turn_event({:sentence_done, idx, text}, s) do
    send_channel(s, {:sentence_done, s.turn, idx})
    put_in(s.reply.sentences[idx], text)
  end

  defp turn_event({:toast, text}, s), do: notify(s, {:toast, text})
  defp turn_event({:notice, text}, s), do: notify(s, {:error, text})
  defp turn_event(:replied, s), do: put_in(s.reply.replied, true)

  ## Output

  defp listen(%{one_shot: true} = s), do: set_state(s, :idle)
  defp listen(%{channel: nil} = s), do: set_state(s, :idle)
  defp listen(s), do: set_state(s, :listening)

  defp set_state(s, state) do
    %{s | state: state, one_shot: s.one_shot and state != :idle}
    |> keep_user_audio()
    |> notify({:state, state})
    |> schedule_idle()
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

  defp generate_reply(ctx) do
    flags = %{before_tools: nil, compacted: false}

    with {:ok, usage, ctx} <- converse(ctx, ctx.request, flags) do
      send(ctx.server, {:turn, ctx.turn, :replied})
      {:ok, usage}
    end
  end

  # One Brain call. Its tool calls run once and feed one continuation.
  defp converse(ctx, request, flags) do
    case Brain.stream(ctx.brain, request, &brain_event(ctx, &1)) do
      {:ok, %{tool_calls: [_ | _] = calls} = result} when is_nil(flags.before_tools) ->
        flush_speech(ctx)
        results = Enum.map(calls, &run_tool(ctx, &1))
        assistant = %{role: :assistant, content: result.text, tool_calls: calls}
        request = %{request | messages: request.messages ++ [assistant | results]}
        converse(ctx, request, %{flags | before_tools: result.text})

      {:ok, result} ->
        flush_speech(ctx)

        if ctx.mode == :voice and Process.get(@speech).text_only do
          text = String.trim((flags.before_tools || "") <> "\n" <> result.text)
          send(ctx.server, {:turn, ctx.turn, {:text_fallback, text}})
        end

        {:ok, result.usage, ctx}

      {:error, %ProviderError{kind: :tools_unsupported} = e} when request.tools != [] ->
        :ok = Settings.put(["memory", "enabled"], false)
        send(ctx.server, {:turn, ctx.turn, {:notice, ProviderError.message(e)}})
        ctx = put_in(ctx.settings["memory"]["enabled"], false)
        converse(ctx, put_tools(request, ctx, []), flags)

      {:error, %ProviderError{kind: :context_length}} when not flags.compacted ->
        session = Sessions.get_session!(ctx.session_id)

        with {:ok, _summary} <- Compactor.compact(session, ctx.project, ctx.settings, ctx.brain) do
          ctx = %{ctx | session: Sessions.get_session!(ctx.session_id)}
          messages = Prompt.messages(ctx.session.id)
          request = put_tools(%{request | messages: messages}, ctx, request.tools)
          converse(ctx, request, %{flags | compacted: true})
        end

      {:error, _} = error ->
        error
    end
  end

  # Every request's system prompt asks for tool calls only when it carries the tools.
  defp put_tools(request, ctx, tools) do
    system = Prompt.system(ctx.project, ctx.session, ctx.mode, tools != [])
    %{request | tools: tools, system: system}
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

  defp flush_speech(%{mode: :text}), do: :ok

  defp flush_speech(ctx) do
    speech = Process.get(@speech)
    Process.put(@speech, %{speech | buf: ""})
    Enum.each(Sentences.flush(speech.buf, ctx.max), &speak(ctx, &1))
  end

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

  defp run_tool(ctx, call) do
    {content, toast} =
      case Tools.run(ctx.project, call.name, call.arguments) do
        {:ok, result, toast} -> {result, toast}
        {:error, reason} -> {reason, nil}
      end

    message = %{
      role: "tool",
      tool_name: call.name,
      tool_args: call.arguments,
      tool_call_id: call.id,
      content: content
    }

    send(ctx.server, {:turn, ctx.turn, {:tool_message, message}})
    if toast, do: send(ctx.server, {:turn, ctx.turn, {:toast, toast}})
    %{role: :tool, tool_call_id: call.id, name: call.name, content: content}
  end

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
