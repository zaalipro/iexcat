defmodule IexcatWeb.AttachmentControllerTest do
  use IexcatWeb.ConnCase

  alias Iexcat.{Attachments, Auth, Projects, Sessions}

  setup %{conn: conn} do
    {:ok, project} = Projects.create_project("Files")
    {:ok, session} = Sessions.create_session(project.id)
    {:ok, file} = Attachments.add(session.id, "my notes.html", "<b>0123456789</b>")
    signed_in = init_test_session(conn, auth_gen: Auth.generation())
    %{conn: signed_in, signed_out: conn, path: ~p"/attachments/#{file.id}"}
  end

  test "a file needs a sign-in", %{signed_out: conn, path: path} do
    assert conn |> get(path) |> redirected_to() == ~p"/login"
  end

  test "it is served as what it is, never as a page", %{conn: conn, path: path} do
    conn = get(conn, path)
    assert response(conn, 200) == "<b>0123456789</b>"
    assert get_resp_header(conn, "content-type") == ["text/plain; charset=utf-8"]
    assert get_resp_header(conn, "x-content-type-options") == ["nosniff"]

    assert get_resp_header(conn, "content-disposition") ==
             ["inline; filename*=UTF-8''my%20notes.html"]
  end

  test "a player can ask for a part", %{conn: conn, path: path} do
    for {range, part, header} <- [
          {"bytes=0-1", "<b", "bytes 0-1/17"},
          {"bytes=13-", "</b>", "bytes 13-16/17"},
          {"bytes=-4", "</b>", "bytes 13-16/17"},
          {"bytes=3-999", "0123456789</b>", "bytes 3-16/17"}
        ] do
      conn = conn |> put_req_header("range", range) |> get(path)
      assert response(conn, 206) == part
      assert get_resp_header(conn, "content-range") == [header]
    end

    for range <- ["bytes=5-2", "bytes=99-", "bytes=0-1,4-5", "bytes=x-y", "lines=1-2"] do
      conn = conn |> put_req_header("range", range) |> get(path)
      assert response(conn, 200) == "<b>0123456789</b>"
    end
  end

  test "a file that isn't there", %{conn: conn} do
    for id <- ["0", "999999", "x", "99999999999999999999"],
        do: assert(conn |> get("/attachments/#{id}") |> response(404) =~ "gone")
  end
end
