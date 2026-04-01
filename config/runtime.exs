import Config

# API Configuration
if api_key = System.get_env("ANTHROPIC_API_KEY") do
  config :claude_code, :api_key, api_key
end

if base_url = System.get_env("ANTHROPIC_BASE_URL") do
  config :claude_code, :api, base_url: base_url
end

if model = System.get_env("CLAUDE_MODEL") do
  config :claude_code, :api, default_model: model
end

# Session storage
if storage_dir = System.get_env("CLAUDE_CODE_STORAGE_DIR") do
  config :claude_code, :session, storage_dir: storage_dir
end

# MCP config path
if mcp_config = System.get_env("CLAUDE_CODE_MCP_CONFIG") do
  config :claude_code, :mcp, config_path: mcp_config
end

# Database path
if db_path = System.get_env("CLAUDE_CODE_DB_PATH") do
  config :claude_code, ClaudeCode.Repo, database: db_path
end
