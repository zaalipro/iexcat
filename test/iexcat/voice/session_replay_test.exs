defmodule Iexcat.Voice.SessionReplayTest do
  # Not async: put_speech/1 sets :groq_base_url.
  use Iexcat.DataCase

  import Test.SessionHelpers

  alias Iexcat.{Projects, Sessions}
  alias Iexcat.Voice.SessionServer
  alias Test.{FakeBrain, FakeSpeech}

  @answer "It is four. That is two and two."

  # The Mouth is a fake Groq, with the options of the test's `speech:` tag.
  setup tags do
    {:ok, project} = Projects.create_project("Session replay test")
    {:ok, session} = Sessions.create_session(project.id)
    put_brain(FakeBrain.start())
    put_speech(FakeSpeech.start(:speech, tags[:speech] || []))
    Phoenix.PubSub.subscribe(Iexcat.PubSub, "session:#{session.id}")
    {:ok, answer} = Sessions.add_message(session.id, %{role: "assistant", content: @answer})
    %{session: session, sid: session.id, answer: answer}
  end

  test "with voice off, an answer is said again and the session is idle after it",
       %{session: session, sid: sid, answer: %{id: id}} do
    # A result waiting to be heard isn't read out after it.
    ready(sid, "best-selling car")
    pid = start_session(session)

    assert SessionServer.replay(pid, id) == :ok
    assert_receive {:session_event, {:state, :thinking}}
    assert_receive {:replaying, ^id}
    assert_receive {:speech_request, "It is four."}, 5_000
    assert_receive {:speech_request, "That is two and two."}, 5_000
    play(pid, :idle)

    # Nothing is asked and nothing is saved.
    refute_receive {:brain_request, 1, _body}, 200
    assert [%{id: ^id, content: @answer, interrupted: false}] = Sessions.transcript(sid)
    assert %{reply: nil, task: nil, one_shot: false} = :sys.get_state(pid)
  end

  test "in continuous voice the session listens after it", %{session: session, answer: answer} do
    pid = start_session(session)
    SessionServer.client(pid, :start)
    assert_receive {:session_event, {:state, :listening}}

    assert SessionServer.replay(pid, answer.id) == :ok
    assert_receive {:session_event, {:state, :thinking}}
    play(pid, :listening)
  end

  test "stopping it leaves the answer as it was", %{session: session, sid: sid, answer: answer} do
    pid = start_session(session)
    assert SessionServer.replay(pid, answer.id) == :ok
    assert_receive {:session_event, {:sentence_done, turn, 0}}, 5_000
    SessionServer.client(pid, {:played, turn, 0})
    SessionServer.client(pid, :interrupt)
    assert_receive {:session_event, {:state, :idle}}
    assert [%{content: @answer, interrupted: false}] = Sessions.transcript(sid)
  end

  # Noise takes the page through "listening", where it forgets the replay. It
  # hears of it again before the words, or they would pass for a new answer.
  test "after a noise the page is told of the replay before its words",
       %{session: session, answer: %{id: id}} do
    pid = start_session(session)
    SessionServer.client(pid, :start)
    assert_receive {:session_event, {:state, :listening}}

    # Suspended, the session gets the noise before anything the Mouth sends.
    :sys.suspend(pid)
    replay = :gen_server.send_request(pid, {:replay, self(), id})
    SessionServer.client(pid, :turn_start)
    :sys.resume(pid)
    assert {:reply, :ok} = :gen_server.receive_response(replay, 5_000)
    assert_receive {:session_event, {:state, :listening}}
    SessionServer.client(pid, :turn_end)
    play(pid, :listening)

    assert page_events() |> Enum.drop_while(&(&1 != {:state, :thinking})) |> Enum.take(6) == [
             {:state, :thinking},
             {:replaying, id},
             {:state, :listening},
             {:state, :thinking},
             {:replaying, id},
             {:caption, :assistant, "It is four.", true}
           ]
  end

  # Going idle in between would close the speaker that the browser opened.
  test "another answer takes its place without an idle",
       %{session: session, sid: sid} = context do
    {:ok, other} = Sessions.add_message(sid, %{role: "assistant", content: "Hello there."})
    pid = start_session(session)
    assert SessionServer.replay(pid, context.answer.id) == :ok
    assert_receive {:session_event, {:sentence_done, _turn, 0}}, 5_000

    assert SessionServer.replay(pid, other.id) == :ok
    refute_received {:session_event, {:state, :idle}}
    assert_receive {:speech_request, "Hello there."}, 5_000
    # The first one's audio is stale now.
    turn = :sys.get_state(pid).turn
    assert_receive {:session_event, {:sentence_done, ^turn, 0}}, 5_000
    SessionServer.client(pid, {:played, turn, 0})
    assert_receive {:session_event, {:state, :idle}}
  end

  test "only a saved answer of this conversation, and not over a reply",
       %{session: session, sid: sid, answer: answer} do
    {:ok, question} = Sessions.add_message(sid, %{role: "user", content: "Two plus two?"})
    {:ok, session2} = Sessions.create_session(session.project_id)
    {:ok, other} = Sessions.add_message(session2.id, %{role: "assistant", content: "Secret."})
    pid = start_session(session)

    for id <- [question.id, other.id, other.id + 1] do
      assert SessionServer.replay(pid, id) == {:error, "That answer isn't in this conversation."}
    end

    :ok = SessionServer.text(pid, "Hello.", false)
    assert_receive {:brain_request, 1, _body}, 5_000
    assert SessionServer.replay(pid, answer.id) == {:error, "Wait until iexcat has finished."}
    refute_received {:speech_request, _input}
  end

  @tag speech: [terms: true]
  @tag :capture_log
  test "a Mouth that can't speak says why", %{session: session, answer: answer} do
    pid = start_session(session)
    assert SessionServer.replay(pid, answer.id) == :ok
    assert_receive {:session_event, {:error, text}}, 5_000
    assert text =~ "accept this model's terms"
    assert_receive {:session_event, {:state, :idle}}
  end

  # What the page got of the session so far.
  defp page_events do
    receive do
      {kind, _value} = event when kind in [:state, :replaying] -> [event | page_events()]
      {:caption, _role, _text, _final?} = event -> [event | page_events()]
    after
      0 -> []
    end
  end
end
