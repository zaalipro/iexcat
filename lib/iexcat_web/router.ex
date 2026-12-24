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
    post "/login/renew", AuthController, :renew
    delete "/logout", AuthController, :delete
  end

  scope "/", IexcatWeb do
    pipe_through [:browser, :require_auth]

    get "/attachments/:id", AttachmentController, :show

    live_session :app, on_mount: {IexcatWeb.Plugs.RequireAuth, :require_auth} do
      live "/", AppLive, :index
      live "/start", AppLive, :start
      live "/s/:session_id", AppLive, :session
      live "/settings", AppLive, :settings
    end
  end
end
