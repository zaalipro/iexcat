defmodule IexcatWeb.AuthController do
  use IexcatWeb, :controller

  alias Iexcat.{Auth, RateLimit}

  def new(conn, _params), do: render_login(conn, nil)

  def create(conn, params) do
    ip = conn.remote_ip |> :inet.ntoa() |> to_string()

    cond do
      not RateLimit.login_allowed?(ip) ->
        conn
        |> put_status(:too_many_requests)
        |> render_login("Too many tries. Wait a minute and try again.")

      Auth.verify_password(params["password"] || "") ->
        conn
        |> configure_session(renew: true)
        |> clear_session()
        |> put_session(:auth_gen, Auth.generation())
        |> put_session(:remember, params["remember"] in ["true", "on"])
        |> redirect(to: ~p"/")

      true ->
        render_login(conn, "That password didn't work.")
    end
  end

  def delete(conn, _params) do
    conn
    |> configure_session(drop: true)
    |> redirect(to: ~p"/login")
  end

  defp render_login(conn, error) do
    render(conn, :login, error: error, host: conn.host, page_title: "Sign in")
  end
end
