defmodule IexcatWeb.HealthControllerTest do
  use IexcatWeb.ConnCase, async: true

  test "GET /healthz returns ok without auth", %{conn: conn} do
    assert response(get(conn, ~p"/healthz"), 200) == "ok"
  end
end
