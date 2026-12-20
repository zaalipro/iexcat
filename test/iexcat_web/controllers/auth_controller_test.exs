defmodule IexcatWeb.AuthControllerTest do
  use IexcatWeb.ConnCase

  alias Iexcat.Auth

  setup do
    previous = System.get_env("IEXCAT_PASSWORD_HASH")
    System.put_env("IEXCAT_PASSWORD_HASH", Argon2.hash_pwd_salt("correct horse"))

    on_exit(fn ->
      if previous,
        do: System.put_env("IEXCAT_PASSWORD_HASH", previous),
        else: System.delete_env("IEXCAT_PASSWORD_HASH")
    end)

    # Each test gets its own client IP so login throttling does not leak across tests.
    ip = {10, 0, :rand.uniform(250), :rand.uniform(250)}
    {:ok, conn: %{build_conn() | remote_ip: ip}}
  end

  test "protected page redirects to /login when signed out", %{conn: conn} do
    conn = get(conn, ~p"/")
    assert redirected_to(conn) == ~p"/login"
  end

  test "wrong password shows an error and stays on /login", %{conn: conn} do
    conn = post(conn, ~p"/login", %{"password" => "wrong"})
    assert html_response(conn, 200) =~ "That password didn&#39;t work."
    assert get_session(conn, :auth_gen) == nil
  end

  test "five failed sign-ins block only that IP, including a subsequent correct password", %{
    conn: conn
  } do
    for _ <- 1..4, do: assert(post(conn, ~p"/login", %{"password" => "wrong"}).status == 200)

    blocked = post(conn, ~p"/login", %{"password" => "wrong"})
    assert html_response(blocked, 429) =~ "15 minutes"
    assert ["900"] = get_resp_header(blocked, "retry-after")
    refute get_session(blocked, :auth_gen)

    retry = post(conn, ~p"/login", %{"password" => "correct horse"})
    assert retry.status == 429
    refute get_session(retry, :auth_gen)
    assert [seconds] = get_resp_header(retry, "retry-after")
    assert String.to_integer(seconds) in 1..900

    other = %{conn | remote_ip: {192, 0, 2, 20}}
    assert redirected_to(post(other, ~p"/login", %{"password" => "correct horse"})) == ~p"/"
  end

  test "a successful login resets failures and doesn't count toward a ban", %{conn: conn} do
    for _ <- 1..2 do
      for _ <- 1..4, do: assert(post(conn, ~p"/login", %{"password" => "wrong"}).status == 200)
      assert redirected_to(post(conn, ~p"/login", %{"password" => "correct horse"})) == ~p"/"
    end
  end

  test "settings require authentication even with a device cookie", %{conn: conn} do
    conn = put_req_cookie(conn, "_iexcat_device", "not-a-login")
    assert redirected_to(get(conn, ~p"/settings")) == ~p"/login"
  end

  # The installer runs Release.reset_password after writing a new
  # IEXCAT_PASSWORD_HASH, so a password set from the command line wins over
  # one changed in Settings.
  test "the installer's password works again after a reset", %{conn: conn} do
    :ok = Auth.change_password("set in settings")
    signed_in = post(conn, ~p"/login", %{"password" => "set in settings"})
    assert redirected_to(signed_in) == ~p"/"
    assert html_response(post(conn, ~p"/login", %{"password" => "correct horse"}), 200)

    :ok = Iexcat.Release.reset_password()

    assert redirected_to(post(conn, ~p"/login", %{"password" => "correct horse"})) == ~p"/"
    assert html_response(post(conn, ~p"/login", %{"password" => "set in settings"}), 200)
    # Devices signed in with the old password are signed out.
    assert redirected_to(signed_in |> recycle() |> get(~p"/")) == ~p"/login"

    # Without a password set in Settings there is nothing to reset.
    generation = Auth.generation()
    :ok = Iexcat.Release.reset_password()
    assert Auth.generation() == generation
  end

  test "correct password signs in and remember sets a 30-day cookie", %{conn: conn} do
    conn = post(conn, ~p"/login", %{"password" => "correct horse", "remember" => "true"})
    assert redirected_to(conn) == ~p"/"
    assert get_session(conn, :auth_gen) == Auth.generation()

    cookie = conn.resp_cookies["_iexcat_key"]
    assert cookie.max_age == 30 * 24 * 60 * 60

    conn = conn |> recycle() |> get(~p"/")
    assert html_response(conn, 200)
  end

  test "the session cookie is secure over https and not over http", %{conn: conn} do
    https = post(conn, "https://www.example.com/login", %{"password" => "correct horse"})
    assert https.resp_cookies["_iexcat_key"].secure == true
    refute Map.has_key?(https.resp_cookies["_iexcat_key"], :max_age)

    http = post(conn, ~p"/login", %{"password" => "correct horse"})
    refute Map.get(http.resp_cookies["_iexcat_key"], :secure, false)
  end

  test "rotate_generation signs out existing cookies", %{conn: conn} do
    conn = post(conn, ~p"/login", %{"password" => "correct horse"})
    assert redirected_to(conn) == ~p"/"
    assert html_response(conn |> recycle() |> get(~p"/"), 200)

    assert :ok = Auth.rotate_generation()

    conn = conn |> recycle() |> get(~p"/")
    assert redirected_to(conn) == ~p"/login"
  end
end
