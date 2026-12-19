defmodule Iexcat.Voice.SessionServer do
  @moduledoc """
  One live voice session: Ears, then the Brain (streaming, with tools), the
  sentence splitter and the Mouth.

  The attached channel drives it with `client/2` and receives
  `{:session_event, event}`:

    * `{:state, :idle | :listening | :thinking | :speaking}`
    * `{:caption, :user | :assistant, text, final?}`
    * `{:audio, turn, idx, rate, pcm}`, then `{:sentence_done, turn, idx}`
    * `{:toast, text}`, `{:error, text}` and `:taken_over`

  State, captions and toasts are also broadcast on `"session:<id>"`.

  Each reply runs in one `Task` tagged with a turn id that only grows.
  Interrupting kills the task and bumps the id, so nothing from the old turn
  reaches the client. The Mouth runs at most two sentences ahead of what the
  client confirmed `played`, and the assistant message keeps only played
  sentences. Settings are read when the user starts talking, so changes apply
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
    :pending_user,
    :idle_timer,
    deferred: [],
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

    s =
      %{s | channel: pid, channel_ref: Process.monitor(pid), deferred: []}
      |> stop_reply()
      |> cancel_ears()
      |> schedule_idle()
      |> broadcast_state()

    {:reply, %{state: s.state, turn: s.turn}, s}
  end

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
    s = %{s | task: nil}

    case result do
      {:ok, usage} -> {:noreply, s |> compact_if_due(usage) |> maybe_finish()}
      {:error, %ProviderError{} = e} -> {:noreply, s |> drop_reply() |> report(e) |> listen()}
    end
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, %{task: %Task{ref: ref}} = s) do
    Logger.error("Session #{s.session_id}: the reply crashed (#{crash_kind(reason)})")

    s = %{s | task: nil} |> drop_reply() |> notify({:error, @crashed}) |> listen()
    {:noreply, s}
  end

  # The user's words are in: reply, then replay what the client sent meanwhile.
  def handle_info({ref, result}, %{transcribing: %Task{ref: ref}} = s) do
    Process.demonitor(ref, [:flush])
    deferred = Enum.reverse(s.deferred)
    s = %{s | transcribing: nil, deferred: []} |> transcribed(result)
    {:noreply, Enum.reduce(deferred, s, &handle_client/2)}
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, %{transcribing: %Task{ref: ref}} = s) do
    Logger.error("Session #{s.session_id}: transcription crashed (#{crash_kind(reason)})")
    s = %{s | transcribing: nil, deferred: []} |> notify({:error, @crashed}) |> listen()
    {:noreply, s}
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

  # While the last turn is transcribed, events wait, in order, as they would
  # in the mailbox of a server blocked on the transcription.
  defp handle_client(event, %{transcribing: %Task{}} = s),
    do: %{s | deferred: [event | s.deferred]}

  defp handle_client(event, s), do: client_event(event, s)

  defp client_event(:start, %{state: :idle} = s), do: listen(s)
  defp client_event(:start, s), do: s
  defp client_event(:pause, s), do: s |> stop_reply() |> cancel_ears() |> set_state(:idle)
  defp client_event(:turn_start, %{state: :idle} = s), do: s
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
    ears = s.ears
    task = Task.async(fn -> Ears.finish(ears) end)
    %{set_state(s, :thinking) | ears: nil, transcribing: task}
  end

  # With no client left there is nobody to reply to: the words wait as a
  # pending user message, as if the reply had been stopped while thinking.
  defp transcribed(s, result) do
    with {:ok, text} <- result,
         {:ok, message} <- save_user_text(s, text) do
      s = %{s | pending_user: nil} |> notify({:caption, :user, message.content, true})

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
  defp save_user_text(%{pending_user: nil} = s, text) do
    if blank?(text) do
      :blank
    else
      {:ok, _} = Sessions.add_message(s.session_id, %{role: "user", content: text})
    end
  end

  defp save_user_text(%{pending_user: pending}, text) do
    if blank?(text) do
      {:ok, pending}
    else
      {:ok, _} = Sessions.update_message(pending, %{content: pending.content <> " " <> text})
    end
  end

  defp blank?(text), do: not String.match?(text, ~r/[\p{L}\p{N}]/u)

  # Everything the reply needs from the database is read here: the task may be
  # killed at any moment, and a process killed mid-query takes its database
  # connection down with it.
  defp start_reply(s, user_message) do
    turn = s.turn + 1
    session = Sessions.get_session!(s.session_id)
    project = Projects.get_project!(session.project_id)
    settings = Mouth.with_keys(s.settings)

    request = %Request{
      system: Prompt.system(project, session),
      messages: Prompt.messages(session.id),
      tools: if(settings["memory"]["enabled"], do: Tools.definitions(), else: []),
      effort: settings["brain"]["effort"]
    }

    ctx = %{
      server: self(),
      turn: turn,
      session_id: s.session_id,
      settings: settings,
      project: project,
      brain: brain_config(settings),
      request: request
    }

    task = Task.async(fn -> run_reply(ctx) end)

    reply = %{
      user: user_message,
      sentences: %{},
      acked: MapSet.new(),
      replied: false,
      assistant: nil
    }

    %{s | turn: turn, task: task, reply: reply}
  end

  defp stop_reply(%{state: state, reply: %{} = reply} = s) when state in [:thinking, :speaking] do
    pending = if state == :thinking, do: reply.user
    %{drop_reply(s) | pending_user: pending} |> listen()
  end

  defp stop_reply(s), do: s

  # Ends the current reply early: the task dies, the turn id moves on, and the
  # saved assistant message is flagged when the client did not hear all of it.
  defp drop_reply(%{reply: nil} = s), do: kill_task(s)

  defp drop_reply(s) do
    %{reply: reply} = s = kill_task(s)

    if reply.assistant && dropped?(reply) do
      {:ok, _} = Sessions.update_message(reply.assistant, %{interrupted: true})
    end

    %{s | reply: nil, turn: s.turn + 1}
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

  # A reply is over once its task has finished and every sentence was played.
  defp maybe_finish(%{task: nil, reply: %{replied: true} = reply} = s) do
    if map_size(reply.sentences) == MapSet.size(reply.acked),
      do: listen(%{s | reply: nil}),
      else: s
  end

  defp maybe_finish(s), do: s

  ## Events from the reply task

  defp turn_event({:sentence, idx, text}, s) do
    s = put_in(s.reply.sentences[idx], text)
    notify(s, {:caption, :assistant, text, true})
  end

  defp turn_event({:audio, idx, rate, pcm}, s) do
    s = if s.state == :speaking, do: s, else: set_state(s, :speaking)
    send_channel(s, {:audio, s.turn, idx, rate, pcm})
    s
  end

  defp turn_event({:sentence_done, idx}, s) do
    send_channel(s, {:sentence_done, s.turn, idx})
    s
  end

  defp turn_event({:toast, text}, s), do: notify(s, {:toast, text})
  defp turn_event({:notice, text}, s), do: notify(s, {:error, text})
  defp turn_event(:replied, s), do: put_in(s.reply.replied, true)

  ## Output

  defp listen(s), do: set_state(s, :listening)

  defp set_state(s, state), do: %{s | state: state} |> notify({:state, state}) |> schedule_idle()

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

  defp run_reply(ctx) do
    with {:ok, settings} <- Mouth.resolve_voice(ctx.settings) do
      ctx = Map.merge(ctx, %{settings: settings, max: Mouth.max_chars(settings)})
      Process.put(@speech, %{buf: "", idx: 0, acked: 0})
      flags = %{continued: false, compacted: false}

      with {:ok, usage, ctx} <- converse(ctx, ctx.request, flags) do
        send(ctx.server, {:turn, ctx.turn, :replied})
        {:ok, usage}
      end
    end
  catch
    {:mouth_error, %ProviderError{} = e} -> {:error, e}
  end

  # One Brain call. Its tool calls run once and feed one continuation.
  defp converse(ctx, request, flags) do
    case Brain.stream(ctx.brain, request, &brain_event(ctx, &1)) do
      {:ok, %{tool_calls: [_ | _] = calls} = result} when not flags.continued ->
        flush_speech(ctx)
        results = Enum.map(calls, &run_tool(ctx, &1))
        assistant = %{role: :assistant, content: result.text, tool_calls: calls}
        request = %{request | messages: request.messages ++ [assistant | results]}
        converse(ctx, request, %{flags | continued: true})

      {:ok, result} ->
        flush_speech(ctx)
        {:ok, result.usage, ctx}

      {:error, %ProviderError{kind: :tools_unsupported} = e} when request.tools != [] ->
        :ok = Settings.put(["memory", "enabled"], false)
        send(ctx.server, {:turn, ctx.turn, {:notice, ProviderError.message(e)}})
        ctx = put_in(ctx.settings["memory"]["enabled"], false)
        converse(ctx, %{request | tools: []}, flags)

      {:error, %ProviderError{kind: :context_length}} when not flags.compacted ->
        session = Sessions.get_session!(ctx.session_id)

        with {:ok, _summary} <- Compactor.compact(session, ctx.project, ctx.settings, ctx.brain) do
          session = Sessions.get_session!(ctx.session_id)

          request = %{
            request
            | system: Prompt.system(ctx.project, session),
              messages: Prompt.messages(session.id)
          }

          converse(ctx, request, %{flags | compacted: true})
        end

      {:error, _} = error ->
        error
    end
  end

  defp brain_event(ctx, {:text, delta}) do
    speech = Process.get(@speech)
    {sentences, rest} = Sentences.split(speech.buf <> delta, ctx.max)
    Process.put(@speech, %{speech | buf: rest})
    Enum.each(sentences, &speak(ctx, &1))
  end

  defp brain_event(_ctx, _event), do: :ok

  defp flush_speech(ctx) do
    speech = Process.get(@speech)
    Process.put(@speech, %{speech | buf: ""})
    Enum.each(Sentences.flush(speech.buf, ctx.max), &speak(ctx, &1))
  end

  defp speak(ctx, text) do
    speech = Process.get(@speech)
    idx = speech.idx
    acked = await_playback(idx, speech.acked)
    tell = fn event -> send(ctx.server, {:turn, ctx.turn, event}) end
    tell.({:sentence, idx, text})

    case Mouth.speak(ctx.settings, text, fn rate, pcm -> tell.({:audio, idx, rate, pcm}) end) do
      :ok ->
        tell.({:sentence_done, idx})
        Process.put(@speech, %{Process.get(@speech) | idx: idx + 1, acked: acked})

      {:error, e} ->
        # Ends the Brain stream too; run_reply turns it into the turn's error.
        throw({:mouth_error, e})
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
