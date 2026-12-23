defmodule Iexcat.Voice.SessionServerTest do
  use Iexcat.DataCase

  import ExUnit.CaptureLog
  import Test.SessionHelpers

  alias Iexcat.{Clock, Projects, ProviderError, Sessions, Settings}
  alias Iexcat.Voice.SessionServer

  # 100 ms of 16 kHz PCM16.
  @frame 3_200
  @silence :binary.copy(<<0>>, @frame)
  @tone :binary.copy(<<1_000::signed-little-16>>, div(@frame, 2))
  @reply_timeout 60_000
  @answer "Two plus two is four."
  @green "Please remember that my favourite colour is green."

  setup do
    {:ok, project} = Projects.create_project("Session test")
    {:ok, session} = Sessions.create_session(project.id)
    %{project: project, session: session}
  end

  # The test process is the session's client. Brain requests go to an
  # endpoint that never answers (see silent_brain/0), so no provider is called.
  test "a reply asks for tool calls only when it sends the tools", %{session: session} do
    put_brain(silent_brain())
    pid = start_session(session)

    :ok = SessionServer.text(pid, "Please save 12345.", false)
    assert_receive {:brain_request, 1, %{"tools" => tools, "messages" => [system | _]}}, 5_000
    assert Enum.map(tools, & &1["function"]["name"]) == ~w(save_memory forget_memory update_notes)
    assert system["content"] =~ "call save_memory in that same reply"

    :ok = Settings.put(["memory", "enabled"], false)
    :ok = SessionServer.text(pid, "Please save 12345.", false)
    assert_receive {:brain_request, 2, %{"messages" => [system | _]} = body}, 5_000
    refute Map.has_key?(body, "tools")
    assert system["content"] =~ "Memory saving is off"
    refute system["content"] =~ "save_memory"
  end

  # Noise during thinking used to cancel the reply, and a blank transcript then
  # asked the Brain again from scratch, so a slow reply could keep restarting.
  test "a blank turn while the reply is thinking lets that reply go on", %{session: session} do
    put_brain(silent_brain())
    :ok = Settings.put(["mouth", "provider"], "groq")
    pid = start_session(session)
    SessionServer.client(pid, :start)
    assert_receive {:session_event, {:state, :listening}}

    :ok = SessionServer.text(pid, "What is two plus two?", true)
    assert_receive {:session_event, {:state, :thinking}}
    assert_receive {:brain_request, 1, _body}, 5_000

    SessionServer.client(pid, :turn_start)
    for _ <- 1..6, do: SessionServer.client(pid, {:audio, @silence})
    SessionServer.client(pid, :turn_end)
    assert_receive {:session_event, {:state, :listening}}
    assert_receive {:session_event, {:state, :thinking}}

    refute_receive {:brain_request, 2, _body}, 1_000
    refute_received {:brain_closed, 1}
    refute_received {:session_event, {:state, _state}}
    assert [%{role: "user", content: "What is two plus two?"}] = Sessions.transcript(session.id)
  end

  # What the held reply said, and how it ended, reach the client in order once
  # the speech turns out blank or cannot be transcribed. Groq's keyless
  # failures log warnings, which are captured.
  for turn <- [:blank, :failed] do
    @tag :capture_log
    test "after a #{turn} turn the held reply's output arrives in order", %{session: session} do
      pid = hold_reply(session)
      answer_and_end(pid, 1, @answer)
      refute_received {:session_event, _event}

      speech(pid, unquote(turn))
      SessionServer.client(pid, :turn_end)

      assert events_until(:listening) ==
               [{:state, :thinking} | ears_error(unquote(turn))] ++ released()
    end
  end

  # Speech that starts while the held turn is transcribed waits until then.
  # It must hold the reply in turn, not let it go on and then cancel it as
  # if the user had heard it. That speech ends before or after the transcript.
  # Groq's keyless failures log warnings, which are captured.
  for turn <- [:blank, :failed], ends <- [:meanwhile, :later] do
    @tag ends: ends
    @tag :capture_log
    test "speech during a #{turn} held turn's transcription keeps the reply held (ends #{ends})",
         %{session: session, ends: ends} do
      pid = hold_reply(session)
      answer_and_end(pid, 1, @answer)
      speech(pid, unquote(turn))

      # Suspended, the session queues the next turn before the first transcript.
      :sys.suspend(pid)
      SessionServer.client(pid, :turn_end)
      SessionServer.client(pid, :turn_start)
      speech(pid, :blank)
      if ends == :meanwhile, do: SessionServer.client(pid, :turn_end)
      :sys.resume(pid)

      assert events_until(:listening) ==
               [{:state, :thinking} | ears_error(unquote(turn))] ++ [{:state, :listening}]

      if ends == :later, do: SessionServer.client(pid, :turn_end)
      assert events_until(:listening) == [{:state, :thinking} | released()]
      refute_receive {:session_event, _event}, 200
    end
  end

  # A takeover while the held turn is transcribed stops the held reply, but
  # the transcript still decides what is asked next, so the session stays
  # thinking, and speech in the new tab holds the next reply.
  test "a takeover during a held turn's transcription stays thinking", %{session: session} do
    pid = hold_reply(session)
    speech(pid, :blank)
    tab = start_tab(pid)

    # Suspended, the session gets the takeover before the transcript. This is
    # SessionServer.attach/2's request, sent from here so it queues after turn_end.
    :sys.suspend(pid)
    SessionServer.client(pid, :turn_end)
    attach = :gen_server.send_request(pid, {:attach, tab})
    :sys.resume(pid)

    assert {:reply, %{state: :thinking}} = :gen_server.receive_response(attach, 5_000)
    assert_receive {:session_event, :taken_over}
    assert_receive {:brain_closed, 1}
    assert_receive {:brain_request, 2, %{"messages" => messages}}, 5_000
    assert %{"role" => "user", "content" => "What is two plus two?"} = List.last(messages)

    send(tab, {:client, :turn_start})
    assert_receive {:tab, {:state, :listening}}
    refute_receive {:brain_closed, 2}, 300
  end

  # The hold key pressed again while the last hold is transcribed waits for
  # the transcript, and the browser keeps its audio open until "listening"
  # answers it. A crashed transcription must not drop that press.
  @tag :capture_log
  test "a rehold that waits behind a crashed transcription still starts its turn",
       %{session: session} do
    put_brain(silent_brain())
    put_speech(held_transcriptions())
    pid = start_session(session)
    SessionServer.client(pid, :ptt_start)
    assert_receive {:session_event, {:state, :listening}}

    speak_words(pid)
    assert_receive {:session_event, {:state, :thinking}}
    assert_receive {:http_request, :speech, %{path: "/audio/transcriptions"}}, 5_000

    SessionServer.client(pid, :ptt_start)
    assert %{transcribing: %Task{pid: task}, deferred: [:ptt_start]} = :sys.get_state(pid)
    Process.exit(task, :kill)

    assert events_until(:listening) == [
             {:error, "Something went wrong with that reply. Try again."},
             {:state, :idle},
             {:state, :listening}
           ]

    assert %{one_shot: true, ears: %{}, transcribing: nil, deferred: []} = :sys.get_state(pid)
  end

  # Speech that starts while the held turn is transcribed is heard before the
  # held reply goes on, also when that transcription crashes. Letting the
  # reply go on first would show what it said, then cut it off.
  @tag :capture_log
  test "speech during a held turn's crashed transcription keeps the reply held",
       %{session: session} do
    put_speech(held_transcriptions())
    pid = hold_reply(session)
    answer_and_end(pid, 1, @answer)
    # A tone, loud enough to be sent to be transcribed.
    speech(pid, :failed)
    SessionServer.client(pid, :turn_end)
    assert_receive {:session_event, {:state, :thinking}}
    assert_receive {:http_request, :speech, %{path: "/audio/transcriptions"}}, 5_000

    SessionServer.client(pid, :turn_start)
    speech(pid, :blank)
    assert %{transcribing: %Task{pid: task}} = :sys.get_state(pid)
    Process.exit(task, :kill)

    assert events_until(:listening) == [
             {:error, "Something went wrong with that reply. Try again."},
             {:state, :listening}
           ]

    assert %{held: [_ | _], ears: %{}} = :sys.get_state(pid)

    # That turn is blank, so the held reply goes on.
    SessionServer.client(pid, :turn_end)
    assert events_until(:listening) == [{:state, :thinking} | released()]
    refute_receive {:session_event, _event}, 200
  end

  # Stopping a held reply stops it as if it were still thinking: nothing it
  # said reaches the client, and its question waits for the next turn.
  for event <- [:interrupt, :pause] do
    test "#{event} during a hold drops the reply's output and keeps its question",
         %{session: session} do
      pid = hold_reply(session)
      answer_and_end(pid, 1, @answer)

      SessionServer.client(pid, unquote(event))
      # Listens again after a pause; does nothing otherwise.
      SessionServer.client(pid, :start)
      SessionServer.client(pid, :turn_start)
      speech(pid, :blank)
      SessionServer.client(pid, :turn_end)

      assert_receive {:brain_request, 2, %{"messages" => messages}}, 5_000
      assert %{"role" => "user", "content" => "What is two plus two?"} = List.last(messages)
      refute_received {:session_event, {:caption, :assistant, _text, _final?}}
      refute_received {:session_event, {:error, _text}}
    end
  end

  # Only Ears is real here (Groq Whisper on a recorded phrase).
  @tag :groq
  test "words while the reply is thinking cancel it and join the user's turn",
       %{session: session} do
    :ok = Settings.put_secret("groq", System.get_env("GROQ_API_KEY"))
    put_brain(silent_brain())
    :ok = Settings.put(["mouth", "provider"], "groq")
    pid = start_session(session)
    SessionServer.client(pid, :start)

    :ok = SessionServer.text(pid, "What is two plus two?", true)
    assert_receive {:brain_request, 1, _body}, 5_000

    say(pid, "Front, center.")
    assert_receive {:brain_request, 2, %{"messages" => messages}}, @reply_timeout
    assert_receive {:brain_closed, 1}
    assert %{"role" => "user", "content" => asked} = List.last(messages)
    assert asked =~ "What is two plus two?"
    assert asked =~ ~r/center/i
    assert [%{role: "user", content: ^asked}] = Sessions.transcript(session.id)
    # A typed message keeps no audio to join, so the words were appended.
    assert :sys.get_state(pid).user_audio == nil
  end

  # The held reply's message is typed, but its kept audio says something
  # else, so the joined transcript (green, then center) replacing the message
  # is told apart from appending, which would keep the typed words.
  @tag :groq
  test "words joining a held reply's message replace it with the joined transcript",
       %{session: session} do
    :ok = Settings.put_secret("groq", System.get_env("GROQ_API_KEY"))
    pid = hold_reply(session)
    %{pcm16k: green} = Test.Speech.say(@green)
    %{pcm16k: front} = Test.Speech.say("Front, center.")
    keep_audio(pid, green)

    say(pid, "Front, center.")
    assert_receive {:brain_request, 2, %{"messages" => messages}}, @reply_timeout
    assert_receive {:brain_closed, 1}
    assert %{"role" => "user", "content" => asked} = List.last(messages)
    assert asked =~ ~r/green.*center/is
    refute asked =~ ~r/two plus two/i
    assert [%{id: id, content: ^asked}] = Sessions.transcript(session.id)
    assert :sys.get_state(pid).user_audio == %{id: id, pcm: green <> front}
  end

  # Both turns are real speech: a spoken message keeps its audio, and words
  # after its reply was stopped while thinking are transcribed once more
  # joined after it, so the message then keeps both turns' audio.
  @tag :groq
  test "words joining an interrupted reply's spoken message are transcribed with its audio",
       %{session: session} do
    :ok = Settings.put_secret("groq", System.get_env("GROQ_API_KEY"))
    put_brain(silent_brain())
    :ok = Settings.put(["mouth", "provider"], "groq")
    pid = start_session(session)
    SessionServer.client(pid, :start)
    %{pcm16k: green} = Test.Speech.say(@green)
    %{pcm16k: front} = Test.Speech.say("Front, center.")

    say(pid, @green)
    assert_receive {:brain_request, 1, _body}, @reply_timeout
    assert [%{id: id, role: "user"}] = Sessions.transcript(session.id)
    assert :sys.get_state(pid).user_audio == %{id: id, pcm: green}

    SessionServer.client(pid, :interrupt)
    say(pid, "Front, center.")
    assert_receive {:brain_request, 2, %{"messages" => messages}}, @reply_timeout
    assert_receive {:brain_closed, 1}
    assert %{"role" => "user", "content" => asked} = List.last(messages)
    assert asked =~ ~r/green.*center/is
    assert [%{id: ^id, content: ^asked}] = Sessions.transcript(session.id)
    assert :sys.get_state(pid).user_audio == %{id: id, pcm: green <> front}
  end

  # Joined audio over the 60 s cap is never sent: the words are appended, and
  # the message keeps no audio, since its text no longer matches it.
  @tag :groq
  test "words that would join past 60 s of audio are appended", %{session: session} do
    :ok = Settings.put_secret("groq", System.get_env("GROQ_API_KEY"))
    pid = hold_reply(session)
    keep_audio(pid, :binary.copy(@silence, 590))

    say(pid, "Front, center.")
    assert_receive {:brain_request, 2, %{"messages" => messages}}, @reply_timeout
    assert %{"role" => "user", "content" => asked} = List.last(messages)
    assert asked =~ ~r/^What is two plus two\? .*center/i
    assert :sys.get_state(pid).user_audio == nil
  end

  # A blank turn has no words to join, so the kept audio is not transcribed
  # again (with no Groq key stored, trying would log a warning) and the held
  # reply goes on. Once it has ended, nothing can join its message any more.
  test "a blank turn over a message with kept audio releases the reply, with no joined request",
       %{session: session} do
    pid = hold_reply(session)
    keep_audio(pid, @tone)
    answer_and_end(pid, 1, @answer)

    log =
      capture_log(fn ->
        speech(pid, :blank)
        SessionServer.client(pid, :turn_end)
        assert events_until(:listening) == [{:state, :thinking} | released()]
      end)

    refute log =~ "joined"
    assert [%{role: "user", content: "What is two plus two?"}] = Sessions.transcript(session.id)
    assert :sys.get_state(pid).user_audio == nil
  end

  # Whether the model also confirms in words after the tool call varies from
  # run to run (gpt-oss-20b sometimes ends with no text), so only the save is
  # asserted.
  @tag :groq
  test "a typed request to save a number saves it",
       %{project: project, session: session} do
    put_groq_brain()
    pid = start_session(session)

    :ok = SessionServer.text(pid, "Please save 12345.", false)
    assert_receive {:session_event, {:toast, "Saved to memory: " <> saved}}, @reply_timeout
    assert_receive {:session_event, {:state, :idle}}, @reply_timeout

    assert digits(saved) =~ "12345"
    assert digits(Projects.read_memory(project)) =~ "12345"
  end

  # The exchange from the bug report: the assistant asked what to remember,
  # and the answer was the number.
  @tag :groq
  test "the answer to the assistant's question about what to save is saved",
       %{project: project, session: session} do
    put_groq_brain()

    for {role, content} <- [
          {"user", "Okay, let's save something in memory."},
          {"assistant", "Sure. What exactly should I remember?"}
        ],
        do: {:ok, _} = Sessions.add_message(session.id, %{role: role, content: content})

    pid = start_session(session)
    :ok = SessionServer.text(pid, "1, 2, 3, 4, 5", false)
    assert_receive {:session_event, {:toast, "Saved to memory: " <> _}}, @reply_timeout
    assert_receive {:session_event, {:state, :idle}}, @reply_timeout
    assert digits(Projects.read_memory(project)) =~ "12345"
  end

  @tag :groq
  test "a typed request to forget something removes only that line",
       %{project: project, session: session} do
    put_groq_brain()
    :ok = Projects.write_memory(project, "- Favourite colour is green\n- Has a cat named Tom\n")
    pid = start_session(session)

    :ok = SessionServer.text(pid, "Forget that I have a cat.", false)
    assert_receive {:session_event, {:toast, "Forgot: " <> _}}, @reply_timeout
    assert_receive {:session_event, {:state, :idle}}, @reply_timeout
    assert Projects.read_memory(project) == "- Favourite colour is green\n"
  end

  @tag :groq
  test "a correction replaces the old line", %{project: project, session: session} do
    put_groq_brain()
    :ok = Projects.write_memory(project, "- Favourite colour is green\n- Has a cat named Tom\n")
    pid = start_session(session)

    text = "You saved my favourite colour wrong. It's blue, not green. Correct your memory."
    :ok = SessionServer.text(pid, text, false)
    assert_receive {:session_event, {:toast, _}}, @reply_timeout
    assert_receive {:session_event, {:state, :idle}}, @reply_timeout
    memory = Projects.read_memory(project)
    assert memory =~ "Has a cat named Tom"
    assert memory =~ ~r/blue/i
    refute memory =~ "Favourite colour is green"
  end

  # Kiritimati is 14 hours ahead of UTC, so for most of the day it is
  # tomorrow there.
  @tag :groq
  test "the assistant knows the local day", %{session: session} do
    put_groq_brain()
    :ok = Settings.put(["clock", "time_zone"], "Pacific/Kiritimati")
    pid = start_session(session)

    :ok = SessionServer.text(pid, "What day of the week is it for me right now?", false)
    assert_receive {:session_event, {:state, :idle}}, @reply_timeout
    [day | _] = String.split(Clock.now("Pacific/Kiritimati"), ",")
    assert [%{role: "assistant", content: answer}] = tl(Sessions.transcript(session.id))
    assert answer =~ day
  end

  # A voice reply that the user started talking over while it was thinking,
  # so it is held. Its Brain request is the first. The Mouth is Groq with no
  # key: the reply shows its first sentence, then fails to speak it.
  defp hold_reply(session) do
    put_brain(silent_brain())
    :ok = Settings.put(["mouth", "provider"], "groq")
    pid = start_session(session)
    SessionServer.client(pid, :start)
    assert_receive {:session_event, {:state, :listening}}

    :ok = SessionServer.text(pid, "What is two plus two?", true)
    assert_receive {:session_event, {:state, :thinking}}
    assert_receive {:session_event, {:caption, :user, _text, true}}
    assert_receive {:brain_request, 1, _body}, 5_000

    SessionServer.client(pid, :turn_start)
    assert_receive {:session_event, {:state, :listening}}
    pid
  end

  # As if the held reply's message had been spoken with Groq Ears: the
  # session keeps `pcm` as its audio.
  defp keep_audio(pid, pcm) do
    :sys.replace_state(pid, fn s -> %{s | user_audio: %{id: s.reply.user.id, pcm: pcm}} end)
  end

  # 0.6 s of digital silence (a blank turn, no request) or of a tone, which
  # Groq Ears with no key fails to transcribe.
  defp speech(pid, :blank), do: for(_ <- 1..6, do: SessionServer.client(pid, {:audio, @silence}))
  defp speech(pid, :failed), do: for(_ <- 1..6, do: SessionServer.client(pid, {:audio, @tone}))

  defp ears_error(:blank), do: []
  defp ears_error(:failed), do: [{:error, no_groq_key()}]

  # What hold_reply/1's reply sends once it goes on: its caption, its failure
  # to speak, then listening again.
  defp released,
    do: [{:caption, :assistant, @answer, true}, {:error, no_groq_key()}, {:state, :listening}]

  defp no_groq_key, do: ProviderError.message(%ProviderError{provider: :groq, kind: :auth})

  defp put_groq_brain do
    brain = Iexcat.Live.groq_brain()
    :ok = Settings.put_secret("brain", brain.api_key)
    put_brain(brain.base_url, brain.model)
  end

  # Pushes a recorded phrase as 100 ms frames between turn_start and turn_end.
  defp say(pid, phrase) do
    %{pcm16k: pcm} = Test.Speech.say(phrase)
    SessionServer.client(pid, :turn_start)
    for frame <- frames(pcm), do: SessionServer.client(pid, {:audio, frame})
    SessionServer.client(pid, :turn_end)
  end

  defp frames(<<frame::binary-size(@frame), rest::binary>>), do: [frame | frames(rest)]
  defp frames(""), do: []
  defp frames(tail), do: [tail]

  defp digits(text), do: String.replace(text, ~r/\D/, "")

  # A Brain endpoint that never answers unless told to (answer_and_end/3), so
  # a reply stays thinking. The test gets {:brain_request, n, body} for each
  # request and {:brain_closed, n} once that request's connection closes.
  defp silent_brain, do: Test.FakeBrain.start()

  # A Groq endpoint that never answers a transcription, so the session stays
  # transcribing, and that rejects the key for speech, as hold_reply/1's
  # keyless Mouth fails. The test gets {:http_request, :speech, req}.
  defp held_transcriptions do
    Test.FakeHttp.start(:speech, fn
      %{path: "/audio/transcriptions"} -> :hold
      _req -> {401, [{"content-type", "application/json"}], ~s({"error":{"message":"Bad key"}})}
    end)
  end
end
