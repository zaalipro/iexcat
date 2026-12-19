defmodule IexcatWeb.HealthController do
  use IexcatWeb, :controller

  def show(conn, _params), do: text(conn, "ok")
end
