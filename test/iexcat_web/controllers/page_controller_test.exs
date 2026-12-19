defmodule IexcatWeb.PageControllerTest do
  use IexcatWeb.ConnCase

  test "GET /", %{conn: conn} do
    conn = conn |> init_test_session(auth_gen: Iexcat.Auth.generation()) |> get(~p"/")
    assert html_response(conn, 200) =~ "Peace of mind from prototype to production"
  end
end
