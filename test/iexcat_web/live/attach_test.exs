defmodule IexcatWeb.AttachTest do
  @moduledoc "Files in the composer, and in the conversation once they are sent."
  use IexcatWeb.ConnCase

  import Phoenix.LiveViewTest

  alias Iexcat.{Attachments, Auth, Projects, Sessions}

  @png <<0x89, "PNG\r\n", 0x1A, "\n", 0::size(92)-unit(8)>>

  setup %{conn: conn} do
    {:ok, project} = Projects.create_project("Attach")
    {:ok, session} = Sessions.create_session(project.id)
    conn = init_test_session(conn, auth_gen: Auth.generation())
    {:ok, view, _html} = live(conn, ~p"/s/#{session.id}")
    %{conn: conn, view: view, sid: session.id, project: project}
  end

  test "a picked file waits above the text field until it is removed", %{view: view, sid: sid} do
    upload = file_input(view, "#attach-form", :files, [entry("cat.png", @png)])
    render_upload(upload, "cat.png", 50)
    assert has_element?(view, "#attachments [data-uploading][style='--p: 50']")

    render_upload(upload, "cat.png", 50)
    refute has_element?(view, "#attachments [data-uploading]")
    assert [%{id: id, name: "cat.png"}] = Attachments.pending(sid)
    assert has_element?(view, "#attached-#{id}[data-file] img[src='/attachments/#{id}']")

    view |> element("#attached-#{id} button") |> render_click()
    refute has_element?(view, "#attachments li")
    assert Attachments.pending(sid) == []
  end

  test "an upload can be cancelled", %{view: view, sid: sid} do
    upload = file_input(view, "#attach-form", :files, [entry("cat.png", @png)])
    render_upload(upload, "cat.png", 50)
    view |> element("#attachments [data-uploading] button") |> render_click()
    refute has_element?(view, "#attachments li")
    assert Attachments.pending(sid) == []
  end

  test "a file no model can read is refused in words", %{view: view, sid: sid} do
    zip = entry("photos.zip", <<"PK", 3, 4, 0xFF>>)
    view |> file_input("#attach-form", :files, [zip]) |> render_upload("photos.zip")
    assert has_element?(view, "#attach-error[role=alert]", "photos.zip can't be sent.")
    assert Attachments.pending(sid) == []

    # The next pick clears it.
    upload = file_input(view, "#attach-form", :files, [entry("cat.png", @png)])
    view |> form("#attach-form") |> render_change(upload)
    refute has_element?(view, "#attach-error")
  end

  test "a file that is too large isn't uploaded", %{view: view} do
    large = entry("film.mp4", :binary.copy("x", Attachments.max_size() + 1))
    upload = file_input(view, "#attach-form", :files, [large])
    view |> form("#attach-form") |> render_change(upload)
    assert has_element?(view, "#attach-error", "film.mp4 is larger than 35 MB.")
    refute has_element?(view, "#attachments li")
  end

  test "of too many files the first ten are taken", %{view: view} do
    files = for n <- 1..12, do: entry("#{n}.png", @png)
    upload = file_input(view, "#attach-form", :files, files)
    view |> form("#attach-form") |> render_change(upload)
    assert has_element?(view, "#attach-error", "One message takes up to 10 files.")
    assert has_element?(view, "#attachments li[title='10.png']")
    refute has_element?(view, "#attachments li[title='11.png']")
  end

  test "files sent, in the conversation and in Activity",
       %{conn: conn, view: view, sid: sid, project: project} do
    {:ok, image} = Attachments.add(sid, "cat.png", @png)
    {:ok, pdf} = Attachments.add(sid, "bill.pdf", "%PDF-1.4")
    assert has_element?(view, "#attached-#{pdf.id}", "bill.pdf")

    {:ok, message} = Sessions.add_message(sid, %{role: "user", content: ""})
    :ok = Attachments.claim(message)
    send(view.pid, {:state, :chatting})
    refute has_element?(view, "#attachments li")

    for place <- ["#chat-message-#{message.id}", "#reader"] do
      assert has_element?(view, "#{place} a[href='/attachments/#{image.id}'] img[alt='cat.png']")
      assert has_element?(view, "#{place} a[href='/attachments/#{pdf.id}']", "bill.pdf")
    end

    assert has_element?(view, "#msg-#{message.id}", "cat.png, bill.pdf")

    # Another conversation has its own.
    {:ok, other} = Sessions.create_session(project.id)
    {:ok, _} = Attachments.add(other.id, "dog.png", @png)
    {:ok, view, _html} = live(conn, ~p"/s/#{other.id}")
    assert has_element?(view, "#attachments li[title='dog.png']")
    render_patch(view, ~p"/s/#{sid}")
    refute has_element?(view, "#attachments li")
  end

  # The words are saved when the user's caption comes, so the files have left the composer.
  test "a spoken message shows with its files at once", %{view: view, sid: sid} do
    {:ok, _} = Attachments.add(sid, "cat.png", @png)
    {:ok, message} = Sessions.add_message(sid, %{role: "user", content: "What is it?"})
    :ok = Attachments.claim(message)
    send(view.pid, {:caption, :user, "What is it?", true})
    assert has_element?(view, "#msg-#{message.id}", "What is it?")
    refute has_element?(view, "#attachments li")
  end

  defp entry(name, content), do: %{name: name, content: content}
end
