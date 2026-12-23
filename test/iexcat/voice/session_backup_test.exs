defmodule Iexcat.Voice.SessionBackupTest do
  @moduledoc """
  The backup model: it takes over a reply when the Brain's own model fails, or
  hasn't started its answer in time.
  """
  # Not async: Iexcat.Keys remembers things node-wide, and app env is set.
  use Iexcat.DataCase

  import ExUnit.CaptureLog
  import Test.SessionHelpers

  alias Iexcat.{Attachments, Brain, Projects, Sessions, Settings}
  alias Iexcat.Voice.SessionServer
  alias Test.{FakeBrain, FakeSpeech}

  @question "What is two plus two?"
  @down {:status, 503, %{"error" => %{"message" => "overloaded"}}}
  @unsupported {:status, 400, %{"error" => %{"message" => "tools are not supported"}}}

  setup do
    {:ok, project} = Projects.create_project("Backup test")
    {:ok, session} = Sessions.create_session(project.id)
    url = FakeBrain.start()
    put_brain(url, "main")
    :ok = Settings.put_many([{["brain", "backup_model"], "spare"}, {["brain", "effort"], "high"}])
    # Long enough for an answer that a test sends at once.
    patience(2_000)
    %{project: project, session: session, url: url}
  end

  defp patience(ms) do
    Application.put_env(:iexcat, :brain_patience_ms, ms)
    on_exit(fn -> Application.delete_env(:iexcat, :brain_patience_ms) end)
  end

  defp ask(pid), do: :ok = SessionServer.text(pid, @question, false)

  defp request(n) do
    assert_receive {:brain_request, ^n, body}, 5_000
    body
  end

  test "it answers when the model fails, with the same question and tools", %{session: session} do
    pid = start_session(session)
    ask(pid)
    main = request(1)
    assert %{"model" => "main", "reasoning_effort" => "high"} = main

    log =
      capture_log(fn ->
        :ok = FakeBrain.answer(1, @down)
        spare = request(2)
        assert spare["model"] == "spare"
        # It may not take the other's effort.
        refute Map.has_key?(spare, "reasoning_effort")
        assert Map.take(spare, ~w(messages tools)) == Map.take(main, ~w(messages tools))
        answer_and_end(pid, 2, "Four.")
      end)

    assert log =~ "main failed with unknown"
    assert_receive {:session_event, {:toast, "main failed, so spare is answering."}}
    refute_received {:session_event, {:error, _}}
    assert [%{content: "Four."}] = rows(session.id, "assistant")

    # The next reply starts with the main model again.
    ask(pid)
    assert request(3)["model"] == "main"
  end

  test "it answers when the model is slow, whose request ends", %{session: session} do
    patience(1_000)
    pid = start_session(session)
    ask(pid)
    assert request(1)["model"] == "main"
    assert request(2)["model"] == "spare"
    assert_receive {:brain_closed, 1}, 5_000
    assert_receive {:session_event, {:toast, "main took too long, so spare is answering."}}

    # The backup may take as long as it needs.
    refute_receive {:brain_closed, 2}, 300
    answer_and_end(pid, 2, "Four.")
    assert [%{content: "Four."}] = rows(session.id, "assistant")
  end

  test "a model that was sent a file gets longer", %{session: session} do
    patience(50)
    {:ok, _file} = Attachments.add(session.id, "list.txt", "Milk")
    pid = start_session(session)
    ask(pid)
    request(1)
    refute_receive {:brain_request, 2, _body}, 300
    answer_and_end(pid, 1, "Milk.")
  end

  test "it speaks the answer in voice mode", %{session: session} do
    put_speech(FakeSpeech.start(:speech))
    patience(100)
    pid = start_session(session)
    SessionServer.client(pid, :start)
    assert_receive {:session_event, {:state, :listening}}, 5_000
    :ok = SessionServer.text(pid, @question, true)
    assert_receive {:session_event, {:state, :thinking}}, 5_000
    # On a busy computer, the first request may end before it arrives.
    assert_receive {:brain_request, n, %{"model" => "spare"}}, 5_000
    :ok = FakeBrain.answer(n, "Four. That is all.")
    play(pid)
    assert [%{content: "Four. That is all."}] = rows(session.id, "assistant")
  end

  # Nor is the model asked again without the file, which wasn't the reason.
  test "an error after the answer began isn't answered twice", %{session: session} do
    {:ok, _file} = Attachments.add(session.id, "list.txt", "Milk")
    pid = start_session(session)
    error = %{error: %{message: "cut off"}}

    for {backup, n} <- [{"spare", 1}, {"", 2}] do
      :ok = Settings.put(["brain", "backup_model"], backup)
      ask(pid)
      assert inspect(request(n)) =~ "Milk"
      :ok = FakeBrain.answer(n, [FakeBrain.text("Four, "), error])
      assert_receive {:session_event, {:error, message}}, 5_000
      assert message =~ "cut off"
      assert_receive {:session_event, {:state, :idle}}, 5_000
    end

    refute_receive {:brain_request, 3, _body}, 200
  end

  test "it goes on after tool calls that ran, which don't run again", %{
    project: project,
    session: session
  } do
    pid = start_session(session)
    ask(pid)
    request(1)
    save = FakeBrain.tool_call(0, "call_1", "save_memory", %{"text" => "Likes green."})
    :ok = FakeBrain.answer(1, [save])
    main = request(2)
    assert main["model"] == "main"

    capture_log(fn ->
      :ok = FakeBrain.answer(2, @down)
      spare = request(3)
      assert spare["model"] == "spare"
      assert spare["messages"] == main["messages"]
      answer_and_end(pid, 3, "Saved.")
    end)

    assert Projects.read_memory(project) == "- Likes green.\n"
    assert [%{tool_name: "save_memory"}] = rows(session.id, "tool")
  end

  test "when it fails too, its error is shown", %{session: session} do
    pid = start_session(session)
    ask(pid)
    request(1)

    capture_log(fn ->
      :ok = FakeBrain.answer(1, @down)
      request(2)
      :ok = FakeBrain.answer(2, {:status, 401, %{"error" => %{"message" => "no"}}})
      assert_receive {:session_event, {:error, message}}, 5_000
      assert message =~ "rejected the key"
    end)

    refute_receive {:brain_request, 3, _body}, 200
  end

  # That has its own solution, with the same model.
  test "a model that refuses tools is asked again without them", %{session: session} do
    pid = start_session(session)
    ask(pid)
    request(1)
    :ok = FakeBrain.answer(1, @unsupported)
    assert %{"model" => "main"} = body = request(2)
    refute Map.has_key?(body, "tools")
    answer_and_end(pid, 2, "Four.")
  end

  # Its own model called a tool and then failed; the backup can't call any.
  test "a backup that refuses tools goes on without them, for this reply only", %{
    project: project,
    session: session
  } do
    pid = start_session(session)
    ask(pid)
    request(1)
    save = FakeBrain.tool_call(0, "call_1", "save_memory", %{"text" => "Likes green."})
    :ok = FakeBrain.answer(1, [save])
    request(2)

    capture_log(fn ->
      :ok = FakeBrain.answer(2, @down)
      assert %{"model" => "spare", "tools" => [_ | _]} = request(3)
      :ok = FakeBrain.answer(3, @unsupported)
      assert %{"model" => "spare"} = body = request(4)
      refute Map.has_key?(body, "tools")
      answer_and_end(pid, 4, "Saved.")
    end)

    assert Projects.read_memory(project) == "- Likes green.\n"
    refute_received {:session_event, {:error, _}}
    ask(pid)
    assert %{"model" => "main", "tools" => [_ | _]} = request(5)
  end

  test "it answers when what the model could try again is used up", %{session: session} do
    pid = start_session(session)
    ask(pid)
    request(1)
    save = FakeBrain.tool_call(0, "call_1", "save_memory", %{"text" => "Likes green."})
    :ok = FakeBrain.answer(1, [save])
    request(2)

    capture_log(fn ->
      # It called one, so this isn't about tools it doesn't support.
      :ok = FakeBrain.answer(2, @unsupported)
      assert request(3)["model"] == "spare"
      answer_and_end(pid, 3, "Saved.")
    end)
  end

  test "it answers when the conversation is too long and can't be made shorter", %{
    session: session
  } do
    :ok = Settings.put(["memory", "keep_recent"], 1)
    for n <- 1..3, do: Sessions.add_message(session.id, %{role: "user", content: "Line #{n}"})
    long = %{"error" => %{"message" => "maximum context length exceeded"}}
    pid = start_session(session)
    ask(pid)
    request(1)

    capture_log(fn ->
      :ok = FakeBrain.answer(1, {:status, 400, long})
      # The summary is asked of the main model, which is down by now.
      assert request(2)["model"] == "main"
      :ok = FakeBrain.answer(2, @down)
      assert request(3)["model"] == "spare"
      answer_and_end(pid, 3, "Four.")
    end)
  end

  test "a file that the model refuses is left out before the backup is asked", %{
    session: session
  } do
    {:ok, _file} = Attachments.add(session.id, "list.txt", "Milk")
    refusal = {:status, 400, %{"error" => %{"message" => "no files, please"}}}
    pid = start_session(session)
    ask(pid)
    assert inspect(request(1)) =~ "Milk"
    :ok = FakeBrain.answer(1, refusal)
    body = request(2)
    assert body["model"] == "main"
    refute inspect(body) =~ "Milk"
    answer_and_end(pid, 2, "I can't see it.")

    # And it isn't sent again.
    ask(pid)
    body = request(3)
    assert body["model"] == "main"
    refute inspect(body) =~ "Milk"
  end

  test "the backup is sent the file that the failing model refused", %{session: session} do
    {:ok, _file} = Attachments.add(session.id, "list.txt", "Milk")
    refusal = {:status, 400, %{"error" => %{"message" => "no files, please"}}}
    pid = start_session(session)
    ask(pid)
    request(1)

    capture_log(fn ->
      :ok = FakeBrain.answer(1, refusal)
      refute inspect(request(2)) =~ "Milk"
      :ok = FakeBrain.answer(2, @down)
      body = request(3)
      assert body["model"] == "spare"
      assert inspect(body) =~ "Milk"
      answer_and_end(pid, 3, "Milk.")
    end)

    # It was read, so nothing says that it wasn't.
    refute_received {:session_event, {:error, _}}
  end

  test "it answers when the model fails in the middle of a tool call", %{
    project: project,
    session: session
  } do
    pid = start_session(session)
    ask(pid)
    request(1)
    save = FakeBrain.tool_call(0, "call_1", "save_memory", %{"text" => "Likes green."})

    capture_log(fn ->
      :ok = FakeBrain.answer(1, [save, %{error: %{message: "cut off"}}])
      assert request(2)["model"] == "spare"
      answer_and_end(pid, 2, "Four.")
    end)

    assert Projects.read_memory(project) == ""
  end

  test "it answers when the model sends nothing", %{session: session} do
    pid = start_session(session)
    ask(pid)
    request(1)
    :ok = FakeBrain.answer(1, [])
    assert request(2)["model"] == "spare"
    assert_receive {:session_event, {:toast, "main sent nothing, so spare is answering."}}
    answer_and_end(pid, 2, "Four.")
    refute_received {:session_event, {:error, _}}
  end

  test "when speaking fails, the model's request ends", %{session: session} do
    speech = Test.FakeHttp.start(:broken_speech, fn _req -> {500, [], "down"} end)
    put_speech(speech)
    test = self()

    {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(listen)

    # A Brain that streams a sentence and then stays open.
    start_supervised!(
      {Task,
       fn ->
         {:ok, socket} = :gen_tcp.accept(listen)
         {:ok, _request} = :gen_tcp.recv(socket, 0, 5_000)
         text = Jason.encode!(%{choices: [%{delta: %{content: "One is here. Two is here. "}}]})
         head = "HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\n\r\n"
         :ok = :gen_tcp.send(socket, [head, "data: ", text, "\n\n"])
         :inet.setopts(socket, active: true)
         receive(do: ({:tcp_closed, ^socket} -> send(test, :hung_up)))
       end},
      id: :open_brain
    )

    :ok = Settings.put(["brain", "base_url"], "http://127.0.0.1:#{port}/v1")
    pid = start_session(session)
    SessionServer.client(pid, :start)
    assert_receive {:session_event, {:state, :listening}}, 5_000

    capture_log(fn ->
      :ok = SessionServer.text(pid, @question, true)
      assert_receive {:session_event, {:error, _message}}, 5_000
      assert_receive :hung_up, 2_000
    end)
  end

  test "without a backup, or with the same model as backup, an error is shown", %{
    session: session
  } do
    pid = start_session(session)

    for {backup, n} <- [{"", 1}, {"main", 2}] do
      :ok = Settings.put(["brain", "backup_model"], backup)
      ask(pid)
      request(n)
      capture_log(fn -> :ok = FakeBrain.answer(n, @down) end)
      assert_receive {:session_event, {:error, _message}}, 5_000
      assert_receive {:session_event, {:state, :idle}}, 5_000
    end

    refute_receive {:brain_request, 3, _body}, 200
  end

  test "stopping the reply ends the model's request", %{session: session} do
    pid = start_session(session)
    ask(pid)
    request(1)
    SessionServer.client(pid, :interrupt)
    assert_receive {:brain_closed, 1}, 5_000
    refute_receive {:brain_request, 2, _body}, 200
  end

  # A long call, such as new notes, counts as an answer from its first piece.
  test "the Brain says when a tool call begins", %{url: url} do
    test = self()
    config = %{format: "openai_chat", base_url: url, model: "main", api_key: nil}
    request = %Brain.Request{messages: [%{role: :user, content: "Save it."}]}
    task = Task.async(fn -> Brain.stream(config, request, &send(test, {:event, &1})) end)
    request(1)

    :ok =
      FakeBrain.answer(1, [
        FakeBrain.tool_call(0, "a", "save_memory", %{"text" => "x"}),
        FakeBrain.tool_call(1, "b", "save_memory", %{"text" => "y"})
      ])

    assert {:ok, %{tool_calls: [_, _]}} = Task.await(task)
    assert_received {:event, {:calling, true}}
    assert {:messages, messages} = Process.info(self(), :messages)
    assert [{:tool_call, _}, {:tool_call, _}] = for({:event, event} <- messages, do: event)
  end
end
