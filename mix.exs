defmodule Iexcat.MixProject do
  use Mix.Project

  def project do
    [
      app: :iexcat,
      version: "0.1.0",
      elixir: "~> 1.17",
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      aliases: aliases(),
      deps: deps(),
      compilers: [:phoenix_live_view] ++ Mix.compilers(),
      listeners: [Phoenix.CodeReloader]
    ]
  end

  # Configuration for the OTP application.
  #
  # Type `mix help compile.app` for more information.
  def application do
    [
      mod: {Iexcat.Application, []},
      extra_applications: [:logger, :runtime_tools]
    ]
  end

  def cli do
    [
      preferred_envs: [precommit: :test]
    ]
  end

  # Specifies which paths to compile per environment.
  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  # Specifies your project dependencies.
  #
  # Type `mix help deps` for examples and options.
  defp deps do
    [
      {:phoenix, "~> 1.8.19"},
      {:phoenix_ecto, "~> 4.5"},
      {:ecto_sql, "~> 3.13"},
      {:ecto_sqlite3, ">= 0.0.0"},
      {:phoenix_html, "~> 4.1"},
      {:phoenix_live_reload, "~> 1.2", only: :dev},
      {:phoenix_live_view, "~> 1.2.0"},
      {:lazy_html, ">= 0.1.0", only: :test},
      {:esbuild, "~> 0.10", runtime: Mix.env() == :dev},
      {:tailwind, "~> 0.5", runtime: Mix.env() == :dev},
      {:heroicons,
       github: "tailwindlabs/heroicons",
       tag: "v2.2.0",
       sparse: "optimized",
       app: false,
       compile: false,
       depth: 1},
      {:telemetry_metrics, "~> 1.0"},
      {:telemetry_poller, "~> 1.0"},
      {:jason, "~> 1.2"},
      {:dns_cluster, "~> 0.2.0"},
      {:bandit, "~> 1.5"},
      {:req, "~> 0.7"},
      {:mint_web_socket, "~> 1.0"},
      {:argon2_elixir, "~> 5.0"},
      {:hammer, "~> 7.6"}
    ]
  end

  # Aliases are shortcuts or tasks specific to the current project.
  # For example, to install project dependencies and perform other setup tasks, run:
  #
  #     $ mix setup
  #
  # See the documentation for `Mix` for more info on aliases.
  defp aliases do
    [
      setup: ["deps.get", "ecto.setup", "assets.setup", "assets.build"],
      "ecto.setup": ["ecto.create", "ecto.migrate", "run priv/repo/seeds.exs"],
      "ecto.reset": ["ecto.drop", "ecto.setup"],
      test: ["ecto.create --quiet", "ecto.migrate --quiet", "test"],
      "assets.setup": [
        "tailwind.install --if-missing",
        "esbuild.install --if-missing",
        "assets.vad"
      ],
      "assets.build": ["compile", "tailwind iexcat", "esbuild iexcat"],
      # The VAD files are copied after phx.digest so the large files are not digested.
      "assets.deploy": [
        "tailwind iexcat --minify",
        "esbuild iexcat --minify",
        fn _ -> File.rm_rf!("priv/static/vad") end,
        "phx.digest",
        "assets.vad"
      ],
      "assets.vad": [&npm_ci/1, &copy_vad_files/1],
      precommit: ["compile --warnings-as-errors", "deps.unlock --unused", "format", "test"]
    ]
  end

  # The Docker build has no npm in the Elixir stage; it copies node_modules in instead.
  defp npm_ci(_args) do
    if System.find_executable("npm") do
      {_, 0} =
        System.cmd("npm", ["ci", "--no-audit", "--no-fund"], cd: "assets", into: IO.stream())
    else
      Mix.shell().info("npm not found, using the existing assets/node_modules")
    end
  end

  # The files MicVAD (model v5) fetches at runtime from /vad/, as seen in the
  # WebKit and Firefox network logs. Its JavaScript is bundled into app.js.
  defp copy_vad_files(_args) do
    dest = "priv/static/vad"
    File.rm_rf!(dest)
    File.mkdir_p!(dest)

    vad = "assets/node_modules/@ricky0123/vad-web/dist"
    ort = "assets/node_modules/onnxruntime-web/dist"

    files =
      Enum.map(~w(vad.worklet.bundle.min.js silero_vad_v5.onnx), &Path.join(vad, &1)) ++
        Enum.map(~w(ort-wasm-simd-threaded.mjs ort-wasm-simd-threaded.wasm), &Path.join(ort, &1))

    for file <- files do
      File.exists?(file) || Mix.raise("Missing #{file}. Run `npm ci` in assets/ first.")
      File.cp!(file, Path.join(dest, Path.basename(file)))
    end

    Mix.shell().info("Copied #{length(files)} VAD files into #{dest}")
  end
end
