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
        |> sign_in(Auth.generation())
        |> put_session(:remember, params["remember"] in ["true", "on"])
        |> redirect(to: ~p"/")

      true ->
        render_login(conn, "That password didn't work.")
    end
  end

  @doc """
  Settings → "Sign out of other devices" rotates the generation, then posts
  here with a short-lived token for the new one. This device's cookie moves
  to the new generation, and live pages still open on the old one are
  disconnected; they then fail the sign-in check when they reconnect.
  """
  def renew(conn, %{"token" => token}) do
    case Phoenix.Token.verify(conn, "renew", token, max_age: 60) do
      {:ok, gen} when is_integer(gen) ->
        if gen == Auth.generation() do
          IexcatWeb.Endpoint.broadcast("auth:#{gen - 1}", "disconnect", %{})

          conn
          |> sign_in(gen)
          |> put_flash(:info, "Other devices are signed out.")
          |> redirect(to: ~p"/settings")
        else
          redirect(conn, to: ~p"/login")
        end

      _invalid_or_expired ->
        redirect(conn, to: ~p"/login")
    end
  end

  def renew(conn, _params), do: redirect(conn, to: ~p"/login")

  # The live socket id lets a later generation rotation disconnect open pages.
  defp sign_in(conn, gen) do
    conn
    |> put_session(:auth_gen, gen)
    |> put_session(:live_socket_id, "auth:#{gen}")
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
