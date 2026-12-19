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
  database_path = Path.join(data_dir, "iexcat.db")

  config :iexcat, Iexcat.Repo,
    database: database_path,
    pool_size: String.to_integer(System.get_env("POOL_SIZE") || "5")

  # The secret key base is used to sign/encrypt cookies and other secrets.
  # A default value is used in config/dev.exs and config/test.exs but you
  # want to use a different value for prod and you most likely don't want
  # to check this value into version control, so we use an environment
  # variable instead.
  secret_key_base =
    System.get_env("SECRET_KEY_BASE") ||
      raise """
      environment variable SECRET_KEY_BASE is missing.
      You can generate one by calling: mix phx.gen.secret
      """

  host = System.get_env("PHX_HOST") || "example.com"

  config :iexcat, :dns_cluster_query, System.get_env("DNS_CLUSTER_QUERY")

  config :iexcat, IexcatWeb.Endpoint,
    url: [host: host, port: 443, scheme: "https"],
    http: [
      # Enable IPv6 and bind on all interfaces.
      # Set it to  {0, 0, 0, 0, 0, 0, 0, 1} for local network only access.
      # See the documentation on https://bandit.hexdocs.pm/Bandit.html#t:options/0
      # for details about using IPv6 vs IPv4 and loopback vs public addresses.
      ip: {0, 0, 0, 0, 0, 0, 0, 0}
    ],
    secret_key_base: secret_key_base

  # ## SSL Support
  #
  # To get SSL working, you will need to add the `https` key
  # to your endpoint configuration:
  #
  #     config :iexcat, IexcatWeb.Endpoint,
  #       https: [
  #         ...,
  #         port: 443,
  #         cipher_suite: :strong,
  #         keyfile: System.get_env("SOME_APP_SSL_KEY_PATH"),
  #         certfile: System.get_env("SOME_APP_SSL_CERT_PATH")
  #       ]
  #
  # The `cipher_suite` is set to `:strong` to support only the
  # latest and more secure SSL ciphers. This means old browsers
  # and clients may not be supported. You can set it to
  # `:compatible` for wider support.
  #
  # `:keyfile` and `:certfile` expect an absolute path to the key
  # and cert in disk or a relative path inside priv, for example
  # "priv/ssl/server.key". For all supported SSL configuration
  # options, see https://plug.hexdocs.pm/Plug.SSL.html#configure/1
  #
  # We also recommend setting `force_ssl` in your config/prod.exs,
  # ensuring no data is ever sent via http, always redirecting to https:
  #
  #     config :iexcat, IexcatWeb.Endpoint,
  #       force_ssl: [hsts: true]
  #
  # Check `Plug.SSL` for all available options in `force_ssl`.
end
