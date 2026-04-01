defmodule ClaudeCode.MixProject do
  use Mix.Project

  @version "0.1.0"

  def project do
    [
      app: :claude_code,
      version: @version,
      elixir: "~> 1.17",
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      escript: escript(),
      aliases: aliases(),
      dialyzer: [plt_add_apps: [:mix]],
      test_coverage: [tool: ExCoveralls],
      preferred_cli_env: [
        coveralls: :test,
        "coveralls.detail": :test,
        "coveralls.post": :test,
        "coveralls.html": :test
      ]
    ]
  end

  def application do
    [
      extra_applications: [:logger, :crypto, :ssl, :inets],
      mod: {ClaudeCode.Application, []}
    ]
  end

  defp escript do
    [main_module: ClaudeCode.CLI]
  end

  defp deps do
    [
      # HTTP client
      {:req, "~> 0.5"},

      # JSON
      {:jason, "~> 1.4"},

      # Database (session storage, memory)
      {:ecto_sql, "~> 3.12"},
      {:ecto_sqlite3, "~> 0.17"},

      # Terminal UI — Elm Architecture TUI framework (like Ink/BubbleTea but for BEAM)
      # 24 built-in widgets, double-buffered rendering, GenStage streaming
      # https://github.com/pcharbon70/term_ui
      {:term_ui, "~> 0.2.0"},

      # xxHash64 — for CCH request signing (cch= billing header)
      {:xxhash, "~> 0.3"},

      # Schema validation (like Zod)
      {:ex_json_schema, "~> 0.11"},

      # YAML parsing (for skills/configs)
      {:yaml_elixir, "~> 2.9"},

      # File watching
      {:file_system, "~> 1.0"},

      # Telemetry
      {:telemetry, "~> 1.2"},
      {:telemetry_metrics, "~> 1.0"},

      # MCP Protocol
      {:plug, "~> 1.16"},
      {:bandit, "~> 1.6"},
      {:websock_adapter, "~> 0.5"},

      # PubSub (event bus)
      {:phoenix_pubsub, "~> 2.1"},

      # Crypto (JWT, HMAC)
      {:joken, "~> 2.6"},

      # Dev/Test
      {:dialyxir, "~> 1.4", only: [:dev], runtime: false},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:excoveralls, "~> 0.18", only: :test},
      {:mox, "~> 1.1", only: :test}
    ]
  end

  defp aliases do
    [
      setup: ["deps.get", "ecto.create", "ecto.migrate"],
      test: ["ecto.create --quiet", "ecto.migrate --quiet", "test"]
    ]
  end
end
