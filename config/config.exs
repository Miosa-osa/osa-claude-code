import Config

config :claude_code,
  ecto_repos: [ClaudeCode.Repo]

config :claude_code, ClaudeCode.Repo,
  database: Path.expand("~/.claude_code/claude_code.db"),
  pool_size: 5

config :claude_code, :api,
  base_url: "https://api.anthropic.com",
  default_model: "claude-sonnet-4-6",
  max_tokens: 16_384,
  timeout: 600_000

config :claude_code, :permissions,
  default_mode: :prompt,
  sandbox_enabled: false

config :claude_code, :session,
  storage_dir: Path.expand("~/.claude_code/sessions"),
  max_context_tokens: 200_000,
  compact_threshold: 0.8

config :claude_code, :tools,
  bash_timeout: 120_000,
  max_bash_timeout: 600_000,
  max_output_length: 30_000

config :claude_code, :mcp,
  config_path: Path.expand("~/.claude_code/mcp.json"),
  max_description_length: 2048

config :phoenix_pubsub, ClaudeCode.PubSub,
  adapter: Phoenix.PubSub.PG2

import_config "#{config_env()}.exs"
