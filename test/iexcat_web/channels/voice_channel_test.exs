defmodule IexcatWeb.VoiceChannelTest do
  use IexcatWeb.ChannelCase

  import ExUnit.CaptureLog
  import Phoenix.ConnTest, only: [build_conn: 0, get: 2]
  import Phoenix.LiveViewTest, only: [live: 2, has_element?: 2, has_element?: 3]
  import Test.SessionHelpers, only: [put_speech: 1]

  alias Iexcat.{Auth, Projects, Repo, Searches, Sessions, Settings}
  alias Iexcat.Searches.Search
  alias IexcatWeb.{UserSocket, VoiceChannel}
  alias Phoenix.Socket.Message
  alias Test.{FakeBrain, FakeSpeech}

  # Real Ears, Brain and Mouth calls on free tiers.
  @moduletag timeout: 300_000

  # 100 ms of 16 kHz PCM16.
  @frame 3_200
  @reply_timeout 60_000

  setup tags do
    {:ok, project} = Projects.create_project("Voice test")
    {:ok, session} = Sessions.create_session(project.id)

    if key = System.get_env("GROQ_API_KEY") do
      :ok = Settings.put_secret("groq", key)
      :ok = Settings.put_secret("brain", key)
    end

    if tags[:tts] && System.get_env("IEXCAT_TEST_ELEVENLABS_CREDITS") == "1" do
      if key = System.get_env("ELEVENLABS_API_KEY"),
        do: :ok = Settings.put_secret("elevenlabs", key)
    end

    brain = Iexcat.Live.groq_brain()

    :ok =
      Settings.put(["ears"], %{
        "provider" => "groq",
        "model" => "whisper-large-v3-turbo",
        "language" => "en"
      })

    :ok =
      Settings.put(["brain"], %{
        "format" => brain.format,
        "base_url" => brain.base_url,
        "model" => brain.model,
        "effort" => nil
      })

    :ok = Settings.put(["mouth"], Iexcat.Live.test_mouth())
    :ok = Settings.put(["memory", "enabled"], true)

    token = Phoenix.Token.sign(@endpoint, "voice", %{gen: Auth.generation()})
    {:ok, socket} = connect(UserSocket, %{"token" => token})

    %{project: project, session: session, socket: socket, topic: "voice:#{session.id}"}
  end

  test "typed messages reject blanks and missing Brain settings without saving a turn",
       %{socket: socket, topic: topic, session: session} do
    {:ok, %{state: "idle"}, channel} = join(socket, VoiceChannel, topic)
    :ok = Settings.put(["brain", "base_url"], "")

    for text <- [" \n ", String.duplicate("a", 8001), "Hi"] do
      ref = push(channel, "text", %{"text" => text})
      assert_reply ref, :error, %{reason: reason}, 1000
      assert is_binary(reason)
    end

    assert Sessions.transcript(session.id) == []
  end

  test "idle chat reaches the Brain without speech and returns to idle on failure",
       %{socket: socket, topic: topic, session: session} do
    :ok = Settings.put(["brain", "base_url"], "http://127.0.0.1:1/v1")
    :ok = Settings.put_secret("brain", "")
    :ok = Settings.put_secret("elevenlabs", "")
    :ok = Settings.put(["mouth", "provider"], "elevenlabs")
    {:ok, %{state: "idle"}, channel} = join(socket, VoiceChannel, topic)

    log =
      capture_log(fn ->
        ref = push(channel, "text", %{"text" => "  First line\nsecond line  "})
        assert_reply ref, :ok, %{}, 1000
        assert_push "state", %{state: "chatting"}, 1000
        assert_push "error", %{text: error}, 5000
        assert error =~ "Brain endpoint"
        assert_push "state", %{state: "idle"}, 1000
      end)

    assert log =~ "Session #{session.id}: brain failed with network"
    assert [%{role: "user", content: "First line\nsecond line"}] = Sessions.transcript(session.id)
  end

  # Its Brain can't be reached, so the reply ends at once; the failure's
  # warning is captured.
  @tag :capture_log
  test "a chat-only tab taking over a voice session never triggers playback",
       %{socket: socket, topic: topic} do
    :ok = Settings.put(["brain", "base_url"], "http://127.0.0.1:1/v1")
    :ok = Settings.put_secret("brain", "")
    :ok = Settings.put(["mouth", "provider"], "elevenlabs")
    :ok = Settings.put_secret("elevenlabs", "")
    first = start_talking(socket, topic)
    Process.unlink(first.channel_pid)
    {:ok, _, second} = join(socket, VoiceChannel, topic)
    ref = push(second, "text", %{"text" => "Hi", "audio_response" => false})
    assert_reply ref, :ok, %{}, 1000
    assert_push "state", %{state: "chatting"}, 1000
    assert_push "state", %{state: "idle"}, 5000
  end

  test "a single push-to-talk turn returns to idle instead of leaving voice on",
       %{socket: socket, topic: topic, session: session} do
    {:ok, %{state: "idle"}, channel} = join(socket, VoiceChannel, topic)
    push(channel, "ptt_start")
    assert_push "state", %{state: "listening"}, 1000
    push(channel, "audio", {:binary, <<0::160>>})
    push(channel, "turn_end")
    assert_push "state", %{state: "thinking"}, 1000
    assert_push "state", %{state: "idle"}, 1000
    assert Sessions.transcript(session.id) == []
  end

  test "taking over a held key cancels that recording and permits normal turns",
       %{socket: socket, topic: topic} do
    {:ok, _, first} = join(socket, VoiceChannel, topic)
    Process.unlink(first.channel_pid)
    push(first, "ptt_start")
    assert_push "state", %{state: "listening"}, 1000
    {:ok, %{state: "idle"}, second} = join(socket, VoiceChannel, topic)
    assert_push "taken_over", %{}, 1000
    push(second, "start")
    assert_push "state", %{state: "listening"}, 1000
    push(second, "turn_start")
    push(second, "turn_end")
    assert_push "state", %{state: "thinking"}, 1000
    assert_push "state", %{state: "listening"}, 1000
  end

  test "a stopped push-to-talk turn cannot reopen the microphone or change continuous mode",
       %{socket: socket, topic: topic} do
    {:ok, _, channel} = join(socket, VoiceChannel, topic)
    push(channel, "ptt_start")
    assert_push "state", %{state: "listening"}, 1000
    push(channel, "pause")
    assert_push "state", %{state: "idle"}, 1000
    push(channel, "turn_end")
    push(channel, "start")
    assert_push "state", %{state: "listening"}, 1000
    push(channel, "turn_start")
    push(channel, "turn_end")
    assert_push "state", %{state: "thinking"}, 1000
    assert_push "state", %{state: "listening"}, 1000
  end

  @tag :groq
  test "idle chat saves both sides without playback acknowledgements",
       %{socket: socket, topic: topic, session: session} do
    {:ok, _, channel} = join(socket, VoiceChannel, topic)
    ref = push(channel, "text", %{"text" => "What is 2 + 2? Answer with just the digit."})
    assert_reply ref, :ok, %{}, 1000
    assert_push "state", %{state: "idle"}, @reply_timeout
    refute_push "audio", _, 0

    assert [%{role: "user"}, %{role: "assistant", content: answer}] =
             Sessions.transcript(session.id)

    assert answer =~ "4"
  end

  @tag :groq
  @tag :tts
  test "a spoken question gets a spoken answer", %{socket: socket, topic: topic, session: session} do
    channel = start_talking(socket, topic)
    say(channel, "What is two plus two? Answer in one short sentence.")

    assert_push "state", %{state: "thinking"}, 5_000
    assert_push "audio", {:binary, <<turn::32, 0::16, rate::32, _pcm::binary>>}, @reply_timeout
    assert rate > 8000

    captions = play_reply(channel, turn)
    assert Enum.any?(captions, &(&1 =~ ~r/\b(4|four)\b/i))
    assert length(Sessions.transcript(session.id)) == 2
  end

  @tag :groq
  @tag :tts
  test "interrupt stops audio and saves only what was heard",
       %{socket: socket, topic: topic, session: session} do
    channel = start_talking(socket, topic)
    say(channel, "Count slowly from one to thirty, one number per sentence.")
    assert_push "audio", {:binary, <<turn::32, _::binary>>}, @reply_timeout

    # Ack finished sentences until the one that says "one" has been heard
    # (a model may open with "Sure."), then interrupt.
    hear_until(channel, turn, ~r/\b(one|1)\b/i)
    push(channel, "interrupt", %{})

    # Everything pushed before the server went back to listening was sent
    # before the interrupt; nothing from the old turn may follow it.
    flush_until_state("listening")
    refute_push "audio", {:binary, <<^turn::32, _::binary>>}, 1_500

    assert [%{role: "user"}, %{role: "assistant"} = assistant] = Sessions.transcript(session.id)
    assert assistant.interrupted
    assert assistant.content =~ ~r/\b(one|1)\b/i
    refute assistant.content =~ ~r/\b(thirty|30)\b/i
  end

  @tag :groq
  @tag :tts
  test "remember request saves memory and toasts",
       %{socket: socket, topic: topic, project: project} do
    channel = start_talking(socket, topic)
    say(channel, "Please remember that my favourite colour is green.")

    assert_push "toast", %{text: "Saved to memory" <> _}, @reply_timeout
    assert Projects.read_memory(project) =~ ~r/green/i
  end

  # A backup may transcribe and answer even when it cannot synthesize speech.
  @tag :groq
  test "a rejected key hands over to the backup for Ears and Brain",
       %{socket: socket, topic: topic, session: session} do
    key = System.get_env("GROQ_API_KEY")

    for name <- ~w(groq brain) do
      :ok = Settings.put_secret(name, "gsk_invalid_backup_test")
      :ok = Settings.add_key(name, key)
    end

    :ok = Settings.put(["mouth"], %{Settings.get()["mouth"] | "provider" => "groq"})

    channel = start_talking(socket, topic)
    say(channel, "What is two plus two? Answer in one short sentence.")
    assert_push "state", %{state: "thinking"}, 5000

    if Iexcat.Live.groq_tts?() do
      assert_push "audio", {:binary, <<turn::32, _::binary>>}, @reply_timeout
      play_reply(channel, turn)
    else
      assert_push "state", %{state: "listening"}, @reply_timeout
      refute_push "audio", _, 0
    end

    refute_push "error", _, 0

    assert [%{role: "user", content: question}, %{role: "assistant", content: answer}] =
             Sessions.transcript(session.id)

    assert question =~ ~r/\b(two|2) plus (two|2)\b/i
    assert answer =~ ~r/\b(four|4)\b/i
  end

  @tag :groq
  test "silent turn is ignored", %{socket: socket, topic: topic, session: session} do
    channel = start_talking(socket, topic)

    push(channel, "turn_start", %{})
    for _ <- 1..6, do: push(channel, "audio", {:binary, :binary.copy(<<0, 0>>, div(@frame, 2))})
    push(channel, "turn_end", %{})

    assert_push "state", %{state: "listening"}, 5_000
    assert Sessions.transcript(session.id) == []
  end

  # Transcription runs beside the session process, so a client that joins
  # meanwhile (a reconnect, another device) is attached at once and gets the
  # turn: the user's words, then the reply.
  @tag :groq
  test "joining while a turn is transcribed attaches at once and keeps the turn",
       %{socket: socket, topic: topic} do
    :ok = Settings.put(["mouth"], %{Settings.get()["mouth"] | "provider" => "groq"})

    first = start_talking(socket, topic)
    Process.unlink(first.channel_pid)
    say(first, "Front, center.")
    assert_push "state", %{state: "thinking"}, 5_000

    {:ok, %{state: "thinking"}, second} = join(socket, VoiceChannel, topic)

    # Nothing of the turn reached the first client before it was taken over.
    assert_receive %Message{event: "taken_over"}, 1_000
    refute_received %Message{event: "caption"}

    assert_push "caption", %{role: "user", text: text, final: true}, @reply_timeout
    assert text =~ ~r/center/i
    push(second, "pause", %{})
    assert_push "state", %{state: "idle"}, @reply_timeout
  end

  # The speech is fake, so that the reply can be played on any Groq account.
  # Compaction is due after every reply here; it must not hold the turn, and
  # talking again must not stop it.
  @tag :groq
  test "compaction after a reply runs while the session listens again",
       %{socket: socket, topic: topic, session: session} do
    put_speech(FakeSpeech.start(:speech, transcript: "How many guests are coming?"))
    :ok = Settings.put(["memory"], %{Settings.get()["memory"] | "enabled" => false})
    :ok = Settings.put(["memory", "compact_at"], 1)
    :ok = Settings.put(["memory", "keep_recent"], 2)

    for {role, content} <- [
          {"user", "The launch party budget is 500 dollars."},
          {"assistant", "Got it, 500 dollars."},
          {"user", "Thirty guests."},
          {"assistant", "Thirty guests, noted."}
        ],
        do: {:ok, _} = Sessions.add_message(session.id, %{role: role, content: content})

    channel = start_talking(socket, topic)
    say(channel, "Front, center.")
    assert_push "audio", {:binary, <<turn::32, 0::16, _::binary>>}, @reply_timeout
    play_reply(channel, turn)
    # Back to listening before the summary was written.
    assert Sessions.get_session!(session.id).summary == nil

    # A new turn (silent, so no provider call) while the summary is written.
    push(channel, "turn_start", %{})
    push(channel, "audio", {:binary, :binary.copy(<<0, 0>>, div(@frame, 2))})
    push(channel, "turn_end", %{})

    assert eventually(fn -> Sessions.get_session!(session.id).summary end) =~ "500"
    # The question and its answer stay, whether or not the answer was saved
    # before the compaction read the messages.
    active = Sessions.active_messages(session.id)
    assert [%{role: "user"}, %{role: "assistant"}] = Enum.take(active, -2)
    refute Enum.any?(active, &(&1.content =~ "500 dollars"))
  end

  # A VAD stuck on background noise never sends turn_end. Silence keeps this
  # free of provider calls: the capped turn ends as an empty one.
  test "a turn without turn_end ends by itself after 60 s of audio",
       %{socket: socket, topic: topic, session: session} do
    channel = start_talking(socket, topic)
    silence = :binary.copy(<<0, 0>>, div(@frame, 2))

    push(channel, "turn_start", %{})
    for _ <- 1..610, do: push(channel, "audio", {:binary, silence})

    assert_push "state", %{state: "thinking"}, 5_000
    assert_push "state", %{state: "listening"}, 5_000
    assert Sessions.transcript(session.id) == []
  end

  @tag :groq
  @tag :tts
  test "talking again while thinking merges into one user turn",
       %{socket: socket, topic: topic, session: session} do
    channel = start_talking(socket, topic)
    say(channel, "What is two plus two? Answer in one short sentence.")
    assert_push "state", %{state: "thinking"}, 5_000

    # The server is still transcribing the first turn, so this turn_start
    # reaches it while the reply is thinking, before any audio.
    say(channel, "Front, center.")
    assert_push "state", %{state: "listening"}, 5_000
    assert_push "state", %{state: "thinking"}, 5_000
    assert_push "audio", {:binary, <<turn::32, 0::16, _::binary>>}, @reply_timeout
    play_reply(channel, turn)

    assert [%{role: "user", content: content}, %{role: "assistant"}] =
             Sessions.transcript(session.id)

    assert content =~ ~r/\b(two|2) plus (two|2)\b/i
    assert content =~ ~r/center/i
  end

  @tag :groq
  test "invalid mouth key surfaces one error and returns to listening",
       %{socket: socket, topic: topic} do
    mouth = %{
      Settings.get()["mouth"]
      | "provider" => "elevenlabs",
        "model" => "eleven_flash_v2_5",
        "voice_id" => "cgSgspJ2msm6clMCkdW9",
        "voice_name" => "Jessica"
    }

    :ok = Settings.put(["mouth"], mouth)
    :ok = Settings.put_secret("elevenlabs", "sk_invalid")

    channel = start_talking(socket, topic)
    say(channel, "What is two plus two? Answer in one short sentence.")

    assert_push "error",
                %{text: "ElevenLabs rejected the key. Update it in Settings."},
                @reply_timeout

    assert_push "state", %{state: "listening"}, 5_000
    refute_push "error", _, 1_000
  end

  @tag :groq
  @tag :tts
  test "rejoin during a turn resyncs state and drops stale audio",
       %{socket: socket, topic: topic} do
    channel = start_talking(socket, topic)
    say(channel, "What is two plus two? Answer in one short sentence.")
    assert_push "audio", {:binary, <<old_turn::32, _::binary>>}, @reply_timeout

    Process.unlink(channel.channel_pid)
    ref = leave(channel)
    assert_reply ref, :ok
    flush_pushes()

    # Leaving ends the reply and idles the session; the voice client then
    # pushes start itself.
    {:ok, %{state: state}, channel} = join(socket, VoiceChannel, topic)
    assert state in ["speaking", "listening", "idle"]
    if state == "idle", do: push(channel, "start", %{})

    push(channel, "turn_start", %{})
    refute_push "audio", {:binary, <<^old_turn::32, _::binary>>}, 2_000
  end

  test "socket refuses a token from an old generation" do
    token = Phoenix.Token.sign(@endpoint, "voice", %{gen: Auth.generation()})
    assert {:ok, socket} = connect(UserSocket, %{"token" => token})
    # Shares the LiveView's id, so a sign-out broadcast closes it too.
    assert UserSocket.id(socket) == "auth:#{Auth.generation()}"

    :ok = Auth.rotate_generation()
    assert :error = connect(UserSocket, %{"token" => token})
    assert :error = connect(UserSocket, %{})
  end

  test "the newest channel takes the session over", %{socket: socket, topic: topic} do
    {:ok, %{state: "idle"}, first} = join(socket, VoiceChannel, topic)
    Process.unlink(first.channel_pid)
    ref = Process.monitor(first.channel_pid)

    {:ok, %{state: "idle"}, _second} = join(socket, VoiceChannel, topic)
    assert_push "taken_over", %{}
    assert_receive {:DOWN, ^ref, :process, _, {:shutdown, :taken_over}}
  end

  test "a typed answer is written to its end when its page leaves, and a page that comes back finds it",
       %{socket: socket, topic: topic, session: session} do
    fake_brain()

    for {question, n} <- [{"One", 1}, {"Two", 2}] do
      {:ok, %{state: "idle"}, channel} = join(socket, VoiceChannel, topic)
      ref = push(channel, "text", %{"text" => question})
      assert_reply ref, :ok, %{}, 1_000
      assert_receive {:brain_request, ^n, _body}, 5_000

      Process.unlink(channel.channel_pid)
      ref = Process.monitor(channel.channel_pid)
      leave(channel)
      assert_receive {:DOWN, ^ref, :process, _, _}

      if n == 2 do
        {:ok, %{state: "chatting"}, back} = join(socket, VoiceChannel, topic)
        Process.unlink(back.channel_pid)
      end

      Phoenix.PubSub.subscribe(Iexcat.PubSub, "session:#{session.id}")
      :ok = FakeBrain.answer(n, "Answer #{n}.")
      assert_receive {:state, :idle}, 5_000
      Phoenix.PubSub.unsubscribe(Iexcat.PubSub, "session:#{session.id}")
    end

    assert ["One", "Answer 1.", "Two", "Answer 2."] =
             Enum.map(Sessions.transcript(session.id), & &1.content)
  end

  # The talk screen follows the session process: a page that mounts while the
  # session is live learns its state when the client attaches, and the
  # session goes idle when its client goes away (mic denied, page closed).
  test "the talk screen shows the live state after a remount and idle after the client leaves",
       %{socket: socket, topic: topic, session: session} do
    first = start_talking(socket, topic)
    Process.unlink(first.channel_pid)

    conn =
      build_conn() |> Plug.Test.init_test_session(auth_gen: Auth.generation())

    {:ok, view, _html} = live(conn, "/s/#{session.id}")
    assert has_element?(view, "#orb[data-state=idle]")

    # The reloaded page's voice client joins; the session is still listening.
    {:ok, %{state: "listening"}, second} = join(socket, VoiceChannel, topic)
    assert eventually_element(view, "#orb[data-state=listening]")
    assert has_element?(view, "#state-line", "Listening")

    Process.unlink(second.channel_pid)
    ref = leave(second)
    assert_reply ref, :ok
    assert eventually_element(view, "#orb[data-state=idle]")
  end

  test "joining an unknown session is refused", %{socket: socket} do
    assert {:error, %{reason: "not found"}} = join(socket, VoiceChannel, "voice:999999")
    assert {:error, %{reason: "not found"}} = join(socket, VoiceChannel, "voice:abc")
  end

  # The main screen's list of searches (#searches): a click reads one out, ×
  # removes it. The session queues the searches that exist when it starts,
  # and joining starts it, so each test makes its rows first.

  test "read_search reads a waiting result as text",
       %{socket: socket, topic: topic, session: session} do
    fake_brain()
    %Search{id: id} = ready(session.id, "best-selling car")
    {:ok, %{state: "idle"}, channel} = join(socket, VoiceChannel, topic)

    ref = push(channel, "read_search", %{"id" => id})
    assert_reply ref, :ok, %{}, 1_000
    assert_push "state", %{state: "chatting"}, 1_000
    assert_receive {:brain_request, 1, _body}, 5_000
    # It counts as heard once its text has completed.
    assert Repo.get(Search, id).status == "ready"

    :ok = FakeBrain.answer(1, "About the best-selling car: Toyota leads.")
    assert_push "state", %{state: "idle"}, 5_000
    assert Repo.get(Search, id).status == "delivered"
  end

  test "cancel_search removes a waiting result",
       %{socket: socket, topic: topic, session: session} do
    fake_brain()
    %Search{id: id} = ready(session.id, "best-selling car")
    {:ok, _reply, channel} = join(socket, VoiceChannel, topic)

    ref = push(channel, "cancel_search", %{"id" => id})
    assert_reply ref, :ok, %{}, 1_000
    assert Repo.get(Search, id).status == "cancelled"

    # The session's refusal comes back as the reason.
    ref = push(channel, "cancel_search", %{"id" => id})
    assert_reply ref, :error, %{reason: "That search isn't running or waiting."}, 1_000
  end

  test "a string id is refused", %{socket: socket, topic: topic, session: session} do
    fake_brain()
    %Search{id: id} = ready(session.id, "best-selling car")
    {:ok, _reply, channel} = join(socket, VoiceChannel, topic)

    # The hook sends a number. Only one SQLite can store reaches the
    # session: a bigger one would crash the lookup.
    for event <- ~w(read_search cancel_search replay),
        bad <- ["#{id}", 0, -1, 9_223_372_036_854_775_808, id * 1.0, nil] do
      ref = push(channel, event, %{"id" => bad})
      assert_reply ref, :error, %{reason: "Bad request."}, 1_000
    end

    ref = push(channel, "read_search", %{})
    assert_reply ref, :error, %{reason: "Bad request."}, 1_000

    # The largest is looked up, and isn't there.
    ref = push(channel, "read_search", %{"id" => 9_223_372_036_854_775_807})
    assert_reply ref, :error, %{reason: "That result isn't waiting."}, 1_000

    ref = push(channel, "replay", %{"id" => 9_223_372_036_854_775_807})
    assert_reply ref, :error, %{reason: "That answer isn't in this conversation."}, 1_000

    refute_received %Message{event: "state", payload: %{state: "chatting"}}
    assert Repo.get(Search, id).status == "ready"
  end

  # The Brain at a local endpoint that holds each request until the test
  # answers it. With no key: a live test key would be sent there too.
  defp fake_brain do
    :ok = Settings.put(["brain", "base_url"], FakeBrain.start())
    :ok = Settings.put_secret("brain", "")
  end

  # A finished search, waiting to be read out.
  defp ready(session_id, query) do
    session_id
    |> Searches.start(query)
    |> Searches.finish({:ok, %{provider: "tavily", digest: "d"}})
  end

  defp start_talking(socket, topic) do
    {:ok, %{state: "idle"}, channel} = join(socket, VoiceChannel, topic)
    push(channel, "start", %{})
    assert_push "state", %{state: "listening"}, 1_000
    channel
  end

  # Pushes a committed speech fixture as 100 ms frames between turn_start and turn_end.
  defp say(channel, phrase) do
    %{pcm16k: pcm} = Test.Speech.say(phrase)
    push(channel, "turn_start", %{})
    for frame <- frames(pcm), do: push(channel, "audio", {:binary, frame})
    push(channel, "turn_end", %{})
  end

  defp frames(<<frame::binary-size(@frame), rest::binary>>), do: [frame | frames(rest)]
  defp frames(""), do: []
  defp frames(tail), do: [tail]

  # Plays the reply like the browser: acks every finished sentence until the
  # session is back to listening. Returns the assistant captions in order.
  defp play_reply(channel, turn, captions \\ []) do
    receive do
      %Message{event: "caption", payload: %{role: "assistant", text: text}} ->
        play_reply(channel, turn, captions ++ [text])

      %Message{event: "sentence_done", payload: %{turn: ^turn, idx: idx}} ->
        push(channel, "played", %{"turn" => turn, "idx" => idx})
        play_reply(channel, turn, captions)

      %Message{event: "state", payload: %{state: "listening"}} ->
        captions

      %Message{event: "error", payload: %{text: text}} ->
        flunk("session error: #{text}")
    after
      @reply_timeout -> flunk("the reply did not finish")
    end
  end

  # Acks finished sentences until one matching `regex` was acked (at most 3).
  defp hear_until(channel, turn, regex, captions \\ [], acked \\ 0) do
    receive do
      %Message{event: "caption", payload: %{role: "assistant", text: text}} ->
        hear_until(channel, turn, regex, captions ++ [text], acked)

      %Message{event: "sentence_done", payload: %{turn: ^turn, idx: idx}} ->
        push(channel, "played", %{"turn" => turn, "idx" => idx})

        if Enum.at(captions, idx, "") =~ regex or acked + 1 >= 3,
          do: :ok,
          else: hear_until(channel, turn, regex, captions, acked + 1)

      %Message{event: "error", payload: %{text: text}} ->
        flunk("session error: #{text}")
    after
      @reply_timeout -> flunk("no sentence finished")
    end
  end

  defp eventually_element(view, selector, tries \\ 40) do
    cond do
      has_element?(view, selector) -> true
      tries == 0 -> false
      true -> Process.sleep(50) && eventually_element(view, selector, tries - 1)
    end
  end

  defp eventually(fun, tries \\ 120) do
    case fun.() do
      nil when tries > 0 ->
        Process.sleep(500)
        eventually(fun, tries - 1)

      value ->
        value
    end
  end

  defp flush_until_state(state) do
    receive do
      %Message{event: "state", payload: %{state: ^state}} -> :ok
      %Message{} -> flush_until_state(state)
    after
      5_000 -> flunk("the session did not go back to #{state}")
    end
  end

  defp flush_pushes do
    receive do
      %Message{} -> flush_pushes()
    after
      0 -> :ok
    end
  end
end
