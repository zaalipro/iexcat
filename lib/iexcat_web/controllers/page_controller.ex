defmodule IexcatWeb.PageController do
  use IexcatWeb, :controller

  def home(conn, _params) do
    render(conn, :home)
  end
end
