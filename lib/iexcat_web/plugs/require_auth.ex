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

  def init(opts), do: opts

  def call(conn, _opts) do
    if signed_in?(get_session(conn, :auth_gen)) do
      conn
    else
      conn |> redirect(to: "/login") |> halt()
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
