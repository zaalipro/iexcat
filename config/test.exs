import Config

# Configure your database
#
# The MIX_TEST_PARTITION environment variable can be used
# to provide built-in test partitioning in CI environment.
# Run `mix help test` for more information.
config :iexcat, Iexcat.Repo,
  database:
    Path.expand("../tmp/test/iexcat_test#{System.get_env("MIX_TEST_PARTITION")}.db", __DIR__),
  pool_size: 5,
  pool: Ecto.Adapters.SQL.Sandbox

# Fixed AES-256-GCM key for encrypted secrets in tests.
config :iexcat, :encryption_key, Base.decode64!("4htDXtHfeHwlRZSnjc8DaB01xXzX2V895QCj0Kn1p08=")

# Fast Argon2 hashing in tests.
config :argon2_elixir, t_cost: 1, m_cost: 8

# A short quiet gap before spoken web search answers.
config :iexcat, :web_search_timing, gap_ms: 100

# We don't run a server during test. If one is required,
# you can enable the server option below.
config :iexcat, IexcatWeb.Endpoint,
  http: [ip: {127, 0, 0, 1}, port: 4002],
  secret_key_base: "p4T0yg8qiJ3uvfsHocyhWx1VFE8z2tX48xBMAtaSoKfy3MRPZGh2xuJb3pWpDnGL",
  server: false

# Print only warnings and errors during test
config :logger, level: :warning

# Initialize plugs at runtime for faster test compilation
config :phoenix, :plug_init_mode, :runtime

# Enable helpful, but potentially expensive runtime checks
config :phoenix_live_view,
  enable_expensive_runtime_checks: true

# Sort query params output of verified routes for robust url comparisons
config :phoenix,
  sort_verified_routes_query_params: true
