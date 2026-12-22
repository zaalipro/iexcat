defmodule Iexcat.Application do
  # See https://elixir.hexdocs.pm/Application.html
  # for more information on OTP Applications
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    File.mkdir_p!(Application.fetch_env!(:iexcat, :data_dir))

    children = [
      IexcatWeb.Telemetry,
      Iexcat.Repo,
      {Ecto.Migrator,
       repos: Application.fetch_env!(:iexcat, :ecto_repos), skip: skip_migrations?()},
      {DNSCluster, query: Application.get_env(:iexcat, :dns_cluster_query) || :ignore},
      {Phoenix.PubSub, name: Iexcat.PubSub},
      # Searches still running didn't survive the restart: mark them lost
      # before any session starts. Runs synchronously and keeps no process.
      %{id: :searches_boot, start: {Iexcat.Searches, :mark_lost_on_boot, []}},
      {Iexcat.RateLimit, clean_period: :timer.minutes(1)},
      # One process per live voice session, registered by session id.
      {Registry, keys: :unique, name: Iexcat.Voice.Registry},
      # Which of each provider's keys last worked. Before the sessions, so it
      # outlives them on shutdown.
      Iexcat.Keys,
      # Which MCP protocol each search server speaks, and its session.
      Iexcat.Mcp,
      Iexcat.Voice.SessionSupervisor,
      Iexcat.Catalog,
      # Start to serve requests, typically the last entry
      IexcatWeb.Endpoint
    ]

    # See https://elixir.hexdocs.pm/Supervisor.html
    # for other strategies and supported options
    opts = [strategy: :one_for_one, name: Iexcat.Supervisor]
    Supervisor.start_link(children, opts)
  end

  # Tell Phoenix to update the endpoint configuration
  # whenever the application is updated.
  @impl true
  def config_change(changed, _new, removed) do
    IexcatWeb.Endpoint.config_change(changed, removed)
    :ok
  end

  defp skip_migrations?() do
    # By default, sqlite migrations are run when using a release
    System.get_env("RELEASE_NAME") == nil
  end
end
