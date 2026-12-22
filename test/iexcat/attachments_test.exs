defmodule Iexcat.AttachmentsTest do
  use Iexcat.DataCase

  import Ecto.Query, only: [from: 2]

  alias Iexcat.{Attachments, Projects, Repo, Sessions}
  alias Iexcat.Attachments.Attachment

  @png <<0x89, "PNG\r\n", 0x1A, "\n", 0, 1, 2>>
  @mp4 <<0, 0, 0, 32, "ftypisom", 0, 0, 2, 0>>
  @model "http://brain.example/v1 model-a"

  setup do
    {:ok, project} = Projects.create_project("Attachments test")
    {:ok, session} = Sessions.create_session(project.id)
    Phoenix.PubSub.subscribe(Iexcat.PubSub, "session:#{session.id}")
    %{session: session, sid: session.id}
  end

  test "what a file is comes from its bytes, not from its name", %{sid: sid} do
    files = [
      {@png, "image/png"},
      {<<0xFF, 0xD8, 0xFF, 0xE0, 0>>, "image/jpeg"},
      {<<"RIFF", 1::32, "WEBPVP8 ">>, "image/webp"},
      {"GIF89a...", "image/gif"},
      {@mp4, "video/mp4"},
      {<<20::32, "ftypqt  ", 0>>, "video/quicktime"},
      {<<0x1A, 0x45, 0xDF, 0xA3, 1>>, "video/webm"},
      {"%PDF-1.7\n" <> <<0xFF>>, "application/pdf"},
      # Pages and drawings with scripts are plain text here.
      {"<svg onload='alert(1)'>", "text/plain"},
      {"Grüße", "text/plain"}
    ]

    for {data, type} <- files do
      assert {:ok, %{type: ^type, name: "photo.png", size: size} = file} =
               Attachments.add(sid, "../photo.png", data)

      assert size == byte_size(data)
      assert Attachments.get(file.id).data == data
      :ok = Attachments.remove(sid, file.id)
    end

    for data <- ["", <<"PK", 3, 4, 0, 0xFF>>, <<24::32, "ftypheic", 0>>] do
      assert {:error, text} = Attachments.add(sid, "photo.png", data)
      assert text =~ "photo.png can't be sent."
    end

    assert Attachments.pending(sid) == []
  end

  test "files wait for the next message, which takes them", %{sid: sid} do
    {:ok, %{id: one}} = Attachments.add(sid, "one.png", @png)
    assert_receive {:attachments_changed, ^sid}
    {:ok, %{id: two}} = Attachments.add(sid, "two.mp4", @mp4)
    {:ok, %{id: three}} = Attachments.add(sid, "three.txt", "Three.")
    :ok = Attachments.remove(sid, two)
    # The list carries no data.
    assert [%{id: ^one, data: nil}, %{id: ^three}] = Attachments.pending(sid)

    {:ok, message} = Sessions.add_message(sid, %{role: "user", content: "Look."})
    :ok = Attachments.claim(message)
    assert Attachments.pending(sid) == []
    assert [%{attachments: [%{id: ^one}, %{id: ^three}]}] = Sessions.transcript(sid)

    # A sent file stays, and a later message takes nothing.
    :ok = Attachments.remove(sid, one)
    {:ok, later} = Sessions.add_message(sid, %{role: "user", content: "And now?"})
    :ok = Attachments.claim(later)
    assert [%{attachments: [_, _]}, %{attachments: []}] = Sessions.transcript(sid)
  end

  test "a message takes up to ten files", %{sid: sid} do
    for n <- 1..10, do: {:ok, _} = Attachments.add(sid, "#{n}.txt", "#{n}")
    assert Attachments.add(sid, "11.txt", "11") == {:error, "One message takes up to 10 files."}
  end

  test "files go with their session", %{session: session, sid: sid} do
    {:ok, waiting} = Attachments.add(sid, "waiting.txt", "Hi.")
    sent = send_files(sid, ["a"])
    :ok = Sessions.delete_session(session)
    for id <- [waiting.id | sent], do: assert(Attachments.get(id) == nil)
  end

  test "a request carries the files of the last six messages, unless the model refused them",
       %{sid: sid} do
    [[_old], [refused] | recent] = for n <- 1..7, do: send_files(sid, ["file #{n}"])
    :ok = Attachments.refuse([refused], @model)
    messages = Sessions.active_messages(sid)

    assert Attachments.contents(messages, @model) ==
             recent |> List.flatten() |> Enum.zip(for n <- 3..7, do: "file #{n}") |> Map.new()

    # Another model may take it.
    assert %{^refused => "file 2"} = Attachments.contents(messages, "http://brain.example/v1 b")
  end

  test "the latest files that fit in one request are sent", %{sid: sid} do
    [large, _too_much, small, newest] = send_files(sid, ["a", "b", "c", "d"])
    half = div(Attachments.max_size(), 2)
    # Only their size is large, as saving such files would slow the tests down.
    for {id, size} <- [{large, half - 10}, {large + 1, half}, {newest, half}],
        do: Repo.update_all(from(a in Attachment, where: a.id == ^id), set: [size: size])

    contents = Attachments.contents(Sessions.active_messages(sid), @model)
    assert contents == %{large => "a", small => "c", newest => "d"}
  end

  # A message with these text files. Returns their ids.
  defp send_files(sid, texts) do
    ids =
      for text <- texts do
        {:ok, %{id: id}} = Attachments.add(sid, "file.txt", text)
        id
      end

    {:ok, message} = Sessions.add_message(sid, %{role: "user", content: "Look."})
    :ok = Attachments.claim(message)
    ids
  end
end
