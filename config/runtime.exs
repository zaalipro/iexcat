import Config

# config/runtime.exs is executed for all environments, including
# during releases. It is executed after compilation and before the
# system starts, so it is typically used to load production configuration
# and secrets from environment variables or elsewhere. Do not define
# any compile-time configuration in here, as it won't be applied.
# The block below contains prod specific runtime configuration.

# ## Using releases
#
# If you use `mix release`, you need to explicitly enable the server
# by passing the PHX_SERVER=true when you start it:
#
#     PHX_SERVER=true bin/iexcat start
#
# Alternatively, you can use `mix phx.gen.release` to generate a `bin/server`
# script that automatically sets the env var above.
if System.get_env("PHX_SERVER") do
  config :iexcat, IexcatWeb.Endpoint, server: true
end

config :iexcat, IexcatWeb.Endpoint,
  http: [port: String.to_integer(System.get_env("PORT", "4000"))]

# Where projects (AGENTS.md, MEMORY.md) and, in prod, the SQLite database live.
data_dir =
  case config_env() do
    :test -> Path.expand("../tmp/test/data#{System.get_env("MIX_TEST_PARTITION")}", __DIR__)
    :prod -> System.get_env("IEXCAT_DATA_DIR", "/data")
    :dev -> System.get_env("IEXCAT_DATA_DIR") || Path.expand("../tmp/data", __DIR__)
  end

config :iexcat, :data_dir, data_dir

# AES-256-GCM key for stored API keys: base64 of 32 bytes. Tests set a fixed key in test.exs.
if config_env() != :test do
  encoded =
    System.get_env("IEXCAT_ENCRYPTION_KEY") ||
      if config_env() == :prod,
        do: raise("environment variable IEXCAT_ENCRYPTION_KEY is missing (base64 of 32 bytes)"),
        else: "ZGV2LW9ubHktaWV4Y2F0LWVuY3J5cHRpb24ta2V5ISE="

  case Base.decode64(encoded) do
    {:ok, <<_::binary-32>> = key} -> config :iexcat, :encryption_key, key
    _ -> raise "IEXCAT_ENCRYPTION_KEY must be base64 of exactly 32 bytes"
  end
end

if config_env() == :dev do
  # Reload browser tabs when matching files change.
  config :iexcat, IexcatWeb.Endpoint,
    live_reload: [
      web_console_logger: true,
      patterns: [
        # Static assets, except user uploads
        ~r"priv/static/(?!uploads/).*\.(js|css|png|jpeg|jpg|gif|svg)$"E,
        # Router, Controllers, LiveViews and LiveComponents
        ~r"lib/iexcat_web/router\.ex$"E,
        ~r"lib/iexcat_web/(controllers|live|components)/.*\.(ex|heex)$"E
      ]
    ]
end

if config_env() == :prod do
  config :iexcat, Iexcat.Repo,
    database: Path.join(data_dir, "iexcat.db"),
    pool_size: String.to_integer(System.get_env("POOL_SIZE") || "5")

  secret_key_base =
    System.get_env("SECRET_KEY_BASE") ||
      raise "SECRET_KEY_BASE is missing. Generate one with: openssl rand -base64 48"

  encryption_key =
    with value when is_binary(value) <- System.get_env("IEXCAT_ENCRYPTION_KEY"),
         {:ok, <<_::binary-size(32)>> = key} <- Base.decode64(value) do
      key
    else
      _ ->
        raise "IEXCAT_ENCRYPTION_KEY is missing or is not base64 of 32 bytes. " <>
                "Generate one with: openssl rand -base64 32"
    end

  config :iexcat, :encryption_key, encryption_key
  config :iexcat, :password_hash, System.get_env("IEXCAT_PASSWORD_HASH")
  config :iexcat, :dns_cluster_query, System.get_env("DNS_CLUSTER_QUERY")

  # PHX_HOST is the domain, the public IP or localhost. The browser's origin is
  # checked against the request's own host, so all three work for sockets.
  config :iexcat, IexcatWeb.Endpoint,
    url: [
      host: System.get_env("PHX_HOST", "localhost"),
      port: String.to_integer(System.get_env("IEXCAT_PUBLIC_PORT", "443")),
      scheme: System.get_env("PHX_SCHEME", "https")
    ],
    http: [ip: {0, 0, 0, 0, 0, 0, 0, 0}],
    check_origin: :conn,
    secret_key_base: secret_key_base
end
