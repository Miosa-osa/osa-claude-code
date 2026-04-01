defmodule ClaudeCode.Repo do
  use Ecto.Repo,
    otp_app: :claude_code,
    adapter: Ecto.Adapters.SQLite3
end
