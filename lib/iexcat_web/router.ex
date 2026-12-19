defmodule IexcatWeb.Router do
  use IexcatWeb, :router

  pipeline :browser do
    plug :accepts, ["html"]
    plug :fetch_session
    plug :fetch_live_flash
    plug :put_root_layout, html: {IexcatWeb.Layouts, :root}
    plug :protect_from_forgery
    plug :put_secure_browser_headers
  end

  pipeline :api do
    plug :accepts, ["json"]
  end

  scope "/", IexcatWeb do
    get "/healthz", HealthController, :show
  end

  pipeline :require_auth do
    plug IexcatWeb.Plugs.RequireAuth
  end

  scope "/", IexcatWeb do
    pipe_through :browser

    get "/login", AuthController, :new
    post "/login", AuthController, :create
    delete "/logout", AuthController, :delete
  end

  scope "/", IexcatWeb do
    pipe_through [:browser, :require_auth]

    get "/", PageController, :home
  end

  # Other scopes may use custom stacks.
  # scope "/api", IexcatWeb do
  #   pipe_through :api
  # end
end
