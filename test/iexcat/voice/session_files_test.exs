defmodule Iexcat.Voice.SessionFilesTest do
  # Not async: put_speech/1 sets :groq_base_url.
  use Iexcat.DataCase

  import Test.SessionHelpers

  alias Iexcat.{Attachments, Projects, Sessions}
  alias Iexcat.Voice.SessionServer
  alias Test.{FakeBrain, FakeSpeech}

  @png <<0x89, "PNG\r\n", 0x1A, "\n", 0, 1, 2>>
  @image %{
    "type" => "image_url",
    "image_url" => %{"url" => "data:image/png;base64," <> Base.encode64(@png)}
  }
  @unseen "[The user attached cat.png. You can't see it in this request.]"
  @refusal {:status, 400, %{"error" => %{"message" => "messages[1].content must be a string"}}}

  setup tags do
    {:ok, project} = Projects.create_project("Session files test")
    {:ok, session} = Sessions.create_session(project.id)
    put_brain(FakeBrain.start())
    if tags[:speech], do: put_speech(FakeSpeech.start(:speech, tags.speech))
    %{session: session, sid: session.id}
  end

  test "a typed message takes the files that wait, and later requests carry them too",
       %{session: session, sid: sid} do
    {:ok, _} = Attachments.add(sid, "cat.png", @png)
    {:ok, _} = Attachments.add(sid, "list.txt", "Milk.")
    pid = start_session(session)

    :ok = SessionServer.text(pid, "What is this?", false)
    content = [@image, text("Attached file list.txt:\nMilk."), text("What is this?")]
    assert user_content(1) == [content]
    answer_and_end(pid, 1, "A cat.")
    assert Attachments.pending(sid) == []

    :ok = SessionServer.text(pid, "Is it big?", false)
    assert user_content(2) == [content, "Is it big?"]
  end

  test "files can be sent without words, but not nothing", %{session: session, sid: sid} do
    pid = start_session(session)

    assert SessionServer.text(pid, " ", false) ==
             {:error, "Enter a message of up to 8,000 characters."}

    {:ok, _} = Attachments.add(sid, "cat.png", @png)
    assert SessionServer.text(pid, "", false) == :ok
    assert user_content(1) == [[@image, text("[Sent without a message.]")]]
  end

  @tag speech: [transcript: "What is this?"]
  test "so does a spoken one", %{session: session, sid: sid} do
    {:ok, _} = Attachments.add(sid, "cat.png", @png)
    pid = start_session(session)
    SessionServer.client(pid, :start)
    speak_words(pid)
    assert user_content(1) == [[@image, text("What is this?")]]
    assert [%{content: "What is this?", attachments: [_]}] = rows(sid, "user")
  end

  test "a model that refuses the files answers without them, once told",
       %{session: session, sid: sid} do
    {:ok, _} = Attachments.add(sid, "cat.png", @png)
    pid = start_session(session)
    :ok = SessionServer.text(pid, "What is this?", false)
    assert [[@image, _]] = user_content(1)
    :ok = FakeBrain.answer(1, @refusal)
    assert user_content(2) == [@unseen <> "\n\nWhat is this?"]
    answer_and_end(pid, 2, "I can't see it.")
    assert_receive {:session_event, {:error, text}}
    assert text =~ "answered without cat.png."
    assert text =~ "must be a string"

    :ok = SessionServer.text(pid, "Why?", false)
    assert user_content(3) == [@unseen <> "\n\nWhat is this?", "Why?"]
    answer_and_end(pid, 3, "It has no eyes.")

    # Another model is sent them again.
    {:ok, _} = Iexcat.Repo.query("UPDATE attachments SET refused_by = 'another model'")
    :ok = SessionServer.text(pid, "And now?", false)
    assert [[@image, _], "Why?", "And now?"] = user_content(4)
  end

  # Groq's models take three images in a request, however old they are.
  test "a model that takes fewer files gets the latest message's", %{session: session, sid: sid} do
    pid = start_session(session)
    {:ok, _} = Attachments.add(sid, "cat.png", @png)
    :ok = SessionServer.text(pid, "What is this?", false)
    answer_and_end(pid, 1, "A cat.")

    {:ok, _} = Attachments.add(sid, "dog.png", @png)
    :ok = SessionServer.text(pid, "And this?", false)
    assert [[@image, _], [@image, _]] = user_content(2)
    :ok = FakeBrain.answer(2, @refusal)
    latest = [@unseen <> "\n\nWhat is this?", [@image, text("And this?")]]
    assert user_content(3) == latest
    answer_and_end(pid, 3, "A dog.")
    refute_received {:session_event, {:error, _text}}

    :ok = SessionServer.text(pid, "Thanks.", false)
    assert user_content(4) == latest ++ ["Thanks."]
  end

  # The model takes photos, as it did before, but no videos.
  test "a refused video isn't held against an earlier photo", %{session: session, sid: sid} do
    pid = start_session(session)
    {:ok, _} = Attachments.add(sid, "cat.png", @png)
    :ok = SessionServer.text(pid, "What is this?", false)
    answer_and_end(pid, 1, "A cat.")

    {:ok, _} = Attachments.add(sid, "film.mp4", <<0, 0, 0, 32, "ftypisom">>)
    :ok = SessionServer.text(pid, "And this?", false)
    :ok = FakeBrain.answer(2, @refusal)
    assert [@unseen <> _, [%{"type" => "video_url"}, _]] = user_content(3)
    :ok = FakeBrain.answer(3, @refusal)
    assert [@unseen <> _, "[The user attached film.mp4." <> _] = user_content(4)
    answer_and_end(pid, 4, "I can't tell.")
    assert_receive {:session_event, {:error, "The model answered without film.mp4." <> _}}

    :ok = SessionServer.text(pid, "What colour is the cat?", false)
    assert [[@image, _], "[The user attached film.mp4." <> _, _] = user_content(5)
  end

  test "a text file that is too long for the model doesn't block the conversation",
       %{session: session, sid: sid} do
    {:ok, _} = Attachments.add(sid, "log.txt", String.duplicate("line\n", 20_000))
    {:ok, _} = Attachments.add(sid, "cat.png", @png)
    pid = start_session(session)
    :ok = SessionServer.text(pid, "What failed?", false)
    [[%{"text" => log}, @image, _]] = user_content(1)
    assert String.length(log) < 60_100
    assert log =~ "[The rest is left out.]"

    too_large = {:status, 413, %{"error" => %{"message" => "Request too large"}}}
    :ok = FakeBrain.answer(1, too_large)
    # A text file alone goes as text, since some models take no list.
    [text] = user_content(2)
    assert text =~ "Attached file log.txt"
    :ok = FakeBrain.answer(2, too_large)
    unseen = String.replace(@unseen, "cat.png", "log.txt")
    assert user_content(3) == [Enum.join([unseen, @unseen, "What failed?"], "\n\n")]
    answer_and_end(pid, 3, "I can't see the log.")
    assert_receive {:session_event, {:error, "The model answered without log.txt." <> _}}

    # The picture wasn't to blame, so the next request carries it again.
    :ok = SessionServer.text(pid, "And the picture?", false)
    assert [[%{"text" => ^unseen}, @image, _], _] = user_content(4)
  end

  @tag speech: [transcript: "What is it?"]
  test "words said over a message without any join it", %{session: session, sid: sid} do
    {:ok, _} = Attachments.add(sid, "cat.png", @png)
    pid = start_session(session)
    SessionServer.client(pid, :start)
    assert_receive {:session_event, {:state, :listening}}
    :ok = SessionServer.text(pid, "", true)
    assert [[@image, _]] = user_content(1)
    speak_words(pid)
    assert user_content(2) == [[@image, text("What is it?")]]
    assert [%{content: "What is it?"}] = rows(sid, "user")
  end

  # The files weren't the reason, so they stay.
  test "an error that comes without the files too is shown", %{session: session, sid: sid} do
    {:ok, _} = Attachments.add(sid, "cat.png", @png)
    pid = start_session(session)
    :ok = SessionServer.text(pid, "What is this?", false)
    :ok = FakeBrain.answer(1, {:status, 404, %{"error" => %{"message" => "No such model."}}})
    :ok = FakeBrain.answer(2, {:status, 404, %{"error" => %{"message" => "No such model."}}})
    assert_receive {:session_event, {:error, text}}, 5_000
    assert text =~ "couldn't find that model"
    assert [%{attachments: [%{refused_by: nil}]}] = rows(sid, "user")
  end

  # The endpoint took the request, files and all, and failed while answering.
  # That may pass, or be its way to refuse them.
  test "an error in the middle of the stream leaves the files out of that answer only",
       %{session: session, sid: sid} do
    {:ok, _} = Attachments.add(sid, "cat.png", @png)
    pid = start_session(session)
    :ok = SessionServer.text(pid, "What is this?", false)
    assert [[@image, _]] = user_content(1)
    :ok = FakeBrain.answer(1, [%{error: %{message: "Overloaded"}}])
    assert user_content(2) == [@unseen <> "\n\nWhat is this?"]
    answer_and_end(pid, 2, "I can't see it.")
    assert_receive {:session_event, {:error, text}}
    assert text =~ "answered without cat.png."
    assert text =~ "Overloaded"
    assert [%{attachments: [%{refused_by: nil}]}] = rows(sid, "user")

    :ok = SessionServer.text(pid, "And now?", false)
    assert [[@image, _], "And now?"] = user_content(3)
  end

  defp text(text), do: %{"type" => "text", "text" => text}

  # What the user's messages in Brain request `n` say.
  defp user_content(n) do
    assert_receive {:brain_request, ^n, %{"messages" => messages}}, 5_000
    for %{"role" => "user", "content" => content} <- messages, do: content
  end
end
