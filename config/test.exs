import Config

config :claude_code, ClaudeCode.Repo,
  database: Path.expand("~/.claude_code/test.db"),
  pool: Ecto.Adapters.SQL.Sandbox

config :logger, level: :warning
