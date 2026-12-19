defmodule IexcatWeb.Plugs.RequireAuth do
  @moduledoc "Redirects to /login unless the session's generation matches the current one."
  import Plug.Conn
  import Phoenix.Controller, only: [redirect: 2]

  def init(opts), do: opts

  def call(conn, _opts) do
    gen = get_session(conn, :auth_gen)

    if is_integer(gen) and gen == Iexcat.Auth.generation() do
      conn
    else
      conn |> redirect(to: "/login") |> halt()
    end
  end
end
