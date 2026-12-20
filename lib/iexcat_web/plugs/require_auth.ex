defmodule IexcatWeb.Plugs.RequireAuth do
  @moduledoc """
  Signed-in check for plain requests (plug) and LiveView connections
  (`on_mount`). Both redirect to /login unless the session's `auth_gen`
  matches `Iexcat.Auth.generation/0`.

  The LiveView hook matters because a live socket mounts without going
  through the router's plugs.
  """
  import Plug.Conn
  import Phoenix.Controller, only: [redirect: 2]

  @device_cookie "_iexcat_device"

  def init(opts), do: opts

  def call(conn, _opts) do
    if signed_in?(get_session(conn, :auth_gen)) do
      conn |> put_resp_header("cache-control", "private, no-store") |> identify_device()
    else
      conn |> redirect(to: "/login") |> halt()
    end
  end

  # Audio device IDs are browser-specific. This cookie only identifies a set
  # of server-side preferences and is never used to authenticate a request.
  defp identify_device(conn) do
    conn = fetch_cookies(conn, signed: [@device_cookie])

    case conn.cookies[@device_cookie] do
      nil ->
        id = Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)

        conn
        |> put_resp_cookie(@device_cookie, id,
          sign: true,
          http_only: true,
          same_site: "Lax",
          max_age: 365 * 86_400
        )
        |> put_session(:device_id, id)

      id ->
        if get_session(conn, :device_id) == id, do: conn, else: put_session(conn, :device_id, id)
    end
  end

  def on_mount(:require_auth, _params, session, socket) do
    if signed_in?(session["auth_gen"]) do
      {:cont, socket}
    else
      {:halt, Phoenix.LiveView.redirect(socket, to: "/login")}
    end
  end

  defp signed_in?(gen), do: is_integer(gen) and gen == Iexcat.Auth.generation()
end
