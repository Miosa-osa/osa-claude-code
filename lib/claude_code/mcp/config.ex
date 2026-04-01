defmodule ClaudeCode.MCP.Config do
  @moduledoc """
  MCP configuration loading and management.

  Loads MCP server configurations from multiple sources and merges them
  following the same precedence rules as the TypeScript source:

    enterprise > local (.claude/settings.local.json mcpServers)
                > user (~/.claude/claude.json mcpServers)
                > project (.mcp.json in CWD and parent dirs)

  Each server config gets a `scope` field attached indicating its origin.

  ## Config scopes

    - `:enterprise` — managed-mcp.json (IT/MDM deployed)
    - `:local`      — project-local overrides (gitignored)
    - `:user`       — user-global (~/.claude/claude.json)
    - `:project`    — .mcp.json files traversed from CWD to filesystem root

  ## Server types

  Config maps follow these shapes:

  ### stdio
      %{type: "stdio", command: "npx", args: ["-y", "@my/mcp"], env: %{}}

  ### sse
      %{type: "sse", url: "https://example.com/mcp/sse", headers: %{}}

  ### http (Streamable HTTP)
      %{type: "http", url: "https://example.com/mcp", headers: %{}}

  The `type` field defaults to `"stdio"` when absent (backward compatibility).

  ## Environment variable expansion

  String values in stdio configs support `${VAR}` and `${VAR:-default}`
  syntax, matching `expandEnvVarsInString` from the TS source.

  ## Disabled servers

  A server is considered disabled if it appears in the user or project
  `disabledMcpServers` list.
  """

  require Logger

  @type scope :: :enterprise | :local | :user | :project | :dynamic

  @type stdio_config :: %{
          required(:type) => String.t() | nil,
          required(:command) => String.t(),
          optional(:args) => [String.t()],
          optional(:env) => %{String.t() => String.t()},
          optional(:scope) => scope()
        }

  @type remote_config :: %{
          required(:type) => String.t(),
          required(:url) => String.t(),
          optional(:headers) => %{String.t() => String.t()},
          optional(:scope) => scope()
        }

  @type server_config :: stdio_config() | remote_config()

  @type scoped_config :: map()

  # ── Public API ──────────────────────────────────────────────────────────────

  @doc """
  Load all MCP server configs from all sources, merged with proper precedence.

  Returns `{servers_map, errors}` where `servers_map` is a map of
  `name => scoped_config` and `errors` is a list of `{scope, message}` tuples.

  Options:
    - `:cwd`             — directory to start searching for .mcp.json (default: File.cwd!())
    - `:user_config_dir` — override the default `~/.claude` directory
    - `:expand_vars`     — expand `${VAR}` patterns in string values (default: true)
  """
  @spec load_all(keyword()) :: {%{String.t() => scoped_config()}, [{scope(), String.t()}]}
  def load_all(opts \\ []) do
    cwd = Keyword.get(opts, :cwd, File.cwd!())
    user_config_dir = Keyword.get(opts, :user_config_dir, default_user_config_dir())
    expand_vars = Keyword.get(opts, :expand_vars, true)

    all_errors = []

    # Load in ascending priority order; later maps win.
    {project_servers, project_errors} = load_project_configs(cwd, expand_vars)
    {user_servers, user_errors} = load_user_config(user_config_dir, expand_vars)
    {local_servers, local_errors} = load_local_config(cwd, expand_vars)
    {enterprise_servers, enterprise_errors} = load_enterprise_config(user_config_dir, expand_vars)

    errors = project_errors ++ user_errors ++ local_errors ++ enterprise_errors ++ all_errors

    # Merge: project < user < local < enterprise
    merged =
      project_servers
      |> Map.merge(user_servers)
      |> Map.merge(local_servers)
      |> Map.merge(enterprise_servers)

    {merged, errors}
  end

  @doc """
  Load the .mcp.json config at `path` (without env var expansion or scope injection).
  Returns `{:ok, servers_map}` or `{:error, reason}`.
  """
  @spec load_mcp_json(String.t()) :: {:ok, %{String.t() => map()}} | {:error, term()}
  def load_mcp_json(path) do
    with {:ok, content} <- File.read(path),
         {:ok, json} <- Jason.decode(content) do
      servers = Map.get(json, "mcpServers", %{})
      {:ok, normalize_servers(servers)}
    else
      {:error, :enoent} ->
        {:error, {:file_not_found, path}}

      {:error, %Jason.DecodeError{} = e} ->
        {:error, {:invalid_json, Exception.message(e)}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Write a servers map to a .mcp.json file at `path`.
  The map values should not include `scope` (it is stripped before writing).
  """
  @spec write_mcp_json(String.t(), %{String.t() => map()}) :: :ok | {:error, term()}
  def write_mcp_json(path, servers) do
    # Strip scope before writing
    clean_servers =
      Map.new(servers, fn {name, config} ->
        {name, Map.delete(config, :scope)}
      end)

    json = Jason.encode!(%{mcpServers: clean_servers}, pretty: true)
    File.write(path, json)
  end

  @doc """
  Expand `${VAR}` and `${VAR:-default}` patterns in a string using `System.get_env/1`.
  Returns `{expanded, missing_vars}`.
  """
  @spec expand_env_vars(String.t()) :: {String.t(), [String.t()]}
  def expand_env_vars(value) do
    expand_env_string(value, [], [])
  end

  @doc "Check if a server is disabled in user or local config."
  @spec disabled?(String.t(), keyword()) :: boolean()
  def disabled?(server_name, opts \\ []) do
    user_config_dir = Keyword.get(opts, :user_config_dir, default_user_config_dir())
    cwd = Keyword.get(opts, :cwd, File.cwd!())

    disabled_global = load_disabled_list(Path.join(user_config_dir, "settings.json"))
    disabled_local = load_disabled_list(Path.join([cwd, ".claude", "settings.local.json"]))

    server_name in disabled_global or server_name in disabled_local
  end

  @doc """
  Normalize a raw tool name from an MCP server to a fully-qualified
  `mcp__<server>__<tool>` name following the TS `buildMcpToolName` function.
  """
  @spec build_tool_name(String.t(), String.t()) :: String.t()
  def build_tool_name(server_name, tool_name) do
    "mcp__#{normalize_name(server_name)}__#{normalize_name(tool_name)}"
  end

  @doc """
  Normalize a name to match the API pattern `^[a-zA-Z0-9_-]{1,64}$`.
  Replaces invalid characters with underscores.
  """
  @spec normalize_name(String.t()) :: String.t()
  def normalize_name(name) do
    normalized = Regex.replace(~r/[^a-zA-Z0-9_-]/, name, "_")

    # For claude.ai server names, also collapse consecutive underscores and
    # strip leading/trailing underscores (mirrors the TS normalizeNameForMCP).
    if String.starts_with?(name, "claude.ai ") do
      normalized
      |> String.replace(~r/_+/, "_")
      |> String.trim("_")
    else
      normalized
    end
  end

  @doc "Parse an `mcp__server__tool` name into `{server_name, tool_name}`."
  @spec parse_tool_name(String.t()) :: {:ok, {String.t(), String.t()}} | :error
  def parse_tool_name(name) do
    case String.split(name, "__") do
      ["mcp", server | rest] when server != "" and rest != [] ->
        tool = Enum.join(rest, "__")
        {:ok, {server, tool}}

      _ ->
        :error
    end
  end

  # ── Private: loaders ───────────────────────────────────────────────────────

  # Traverse from `cwd` up to filesystem root collecting .mcp.json files.
  # Files closer to cwd override parent configs (process from root → cwd).
  defp load_project_configs(cwd, expand_vars) do
    dirs = ancestor_dirs(cwd)

    Enum.reduce(dirs, {%{}, []}, fn dir, {servers, errors} ->
      path = Path.join(dir, ".mcp.json")

      case load_config_file(path, :project, expand_vars) do
        {:ok, new_servers} ->
          {Map.merge(servers, new_servers), errors}

        {:error, {:file_not_found, _}} ->
          {servers, errors}

        {:error, reason} ->
          {servers, errors ++ [{:project, format_error(reason, path)}]}
      end
    end)
  end

  defp load_user_config(user_config_dir, expand_vars) do
    path = Path.join(user_config_dir, "settings.json")
    load_settings_mcpservers(path, :user, expand_vars)
  end

  defp load_local_config(cwd, expand_vars) do
    path = Path.join([cwd, ".claude", "settings.local.json"])
    load_settings_mcpservers(path, :local, expand_vars)
  end

  defp load_enterprise_config(user_config_dir, expand_vars) do
    # Enterprise config location: managed-mcp.json alongside CLAUDE.md's
    # getManagedFilePath() result — we use the user_config_dir as a proxy.
    path = Path.join(user_config_dir, "managed-mcp.json")

    case load_config_file(path, :enterprise, expand_vars) do
      {:ok, servers} -> {servers, []}
      {:error, {:file_not_found, _}} -> {%{}, []}
      {:error, reason} -> {%{}, [{:enterprise, format_error(reason, path)}]}
    end
  end

  defp load_settings_mcpservers(path, scope, expand_vars) do
    case File.read(path) do
      {:error, :enoent} ->
        {%{}, []}

      {:error, reason} ->
        {%{}, [{scope, "Failed to read #{path}: #{inspect(reason)}"}]}

      {:ok, content} ->
        case Jason.decode(content) do
          {:error, reason} ->
            {%{}, [{scope, "Invalid JSON in #{path}: #{Exception.message(reason)}"}]}

          {:ok, json} ->
            raw_servers = Map.get(json, "mcpServers", %{})
            servers = normalize_servers(raw_servers)

            servers =
              if expand_vars, do: expand_servers(servers), else: servers

            scoped = add_scope(servers, scope)
            {scoped, []}
        end
    end
  end

  defp load_config_file(path, scope, expand_vars) do
    case load_mcp_json(path) do
      {:ok, servers} ->
        servers = if expand_vars, do: expand_servers(servers), else: servers
        {:ok, add_scope(servers, scope)}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # ── Private: env var expansion ─────────────────────────────────────────────

  defp expand_servers(servers) do
    Map.new(servers, fn {name, config} ->
      {name, expand_config(config)}
    end)
  end

  defp expand_config(%{type: t} = config) when t in [nil, "stdio"] do
    config
    |> update_if_present(:command, &expand_one/1)
    |> update_if_present(:args, fn args -> Enum.map(args, &expand_one/1) end)
    |> update_if_present(:env, fn env ->
      Map.new(env, fn {k, v} -> {k, expand_one(v)} end)
    end)
  end

  defp expand_config(%{type: t} = config) when t in ["sse", "http", "ws"] do
    config
    |> update_if_present(:url, &expand_one/1)
    |> update_if_present(:headers, fn headers ->
      Map.new(headers, fn {k, v} -> {k, expand_one(v)} end)
    end)
  end

  defp expand_config(config), do: config

  defp expand_one(value) do
    {expanded, _missing} = expand_env_string(value, [], [])
    expanded
  end

  # Recursive regex-based env expansion
  defp expand_env_string(value, _acc, missing_acc) do
    result =
      Regex.replace(~r/\$\{([^}]+)\}/, value, fn match, var_content ->
        [var_name | rest] = String.split(var_content, ":-", parts: 2)
        default = List.first(rest)

        case System.get_env(var_name) do
          nil when default != nil ->
            default

          nil ->
            match

          env_val ->
            env_val
        end
      end)

    # Collect missing vars in a second pass
    missing =
      Regex.scan(~r/\$\{([^}]+)\}/, result)
      |> Enum.flat_map(fn [_full, var_content] ->
        [var_name | rest] = String.split(var_content, ":-", parts: 2)

        if System.get_env(var_name) == nil and List.first(rest) == nil,
          do: [var_name],
          else: []
      end)

    {result, missing_acc ++ missing}
  end

  # ── Private: helpers ────────────────────────────────────────────────────────

  defp add_scope(servers, scope) do
    Map.new(servers, fn {name, config} ->
      {name, Map.put(config, :scope, scope)}
    end)
  end

  # Convert string-keyed maps from JSON to atom-keyed maps for consistency
  defp normalize_servers(servers) when is_map(servers) do
    Map.new(servers, fn {name, raw} ->
      {name, normalize_server_config(raw)}
    end)
  end

  defp normalize_servers(_), do: %{}

  defp normalize_server_config(raw) when is_map(raw) do
    raw
    |> Enum.reduce(%{}, fn {k, v}, acc ->
      Map.put(acc, atomize(k), v)
    end)
    |> normalize_args()
    |> normalize_env()
    |> normalize_headers()
  end

  defp normalize_server_config(raw), do: raw

  defp atomize(k) when is_atom(k), do: k

  defp atomize(k) when is_binary(k) do
    try do
      String.to_existing_atom(k)
    rescue
      # If the atom doesn't exist yet, keep as binary to avoid atom table exhaustion
      ArgumentError -> k
    end
  end

  defp atomize(k), do: k

  defp normalize_args(%{args: args} = config) when is_list(args) do
    %{config | args: Enum.map(args, &to_string/1)}
  end

  defp normalize_args(config), do: config

  defp normalize_env(%{env: env} = config) when is_map(env) do
    %{config | env: Map.new(env, fn {k, v} -> {to_string(k), to_string(v)} end)}
  end

  defp normalize_env(config), do: config

  defp normalize_headers(%{headers: headers} = config) when is_map(headers) do
    %{config | headers: Map.new(headers, fn {k, v} -> {to_string(k), to_string(v)} end)}
  end

  defp normalize_headers(config), do: config

  defp load_disabled_list(path) do
    case File.read(path) do
      {:ok, content} ->
        case Jason.decode(content) do
          {:ok, json} -> Map.get(json, "disabledMcpServers", [])
          _ -> []
        end

      _ ->
        []
    end
  end

  defp ancestor_dirs(path) do
    path
    |> Path.split()
    |> Enum.scan("", fn segment, acc ->
      case acc do
        "" -> "/" <> segment
        _ -> acc <> "/" <> segment
      end
    end)
    |> Enum.filter(&File.dir?/1)
  end

  defp default_user_config_dir do
    case System.get_env("CLAUDE_CONFIG_HOME") do
      nil -> Path.expand("~/.claude")
      dir -> dir
    end
  end

  defp format_error(reason, path) do
    "Error reading #{path}: #{inspect(reason)}"
  end

  defp update_if_present(map, key, fun) do
    case Map.get(map, key) do
      nil -> map
      val -> Map.put(map, key, fun.(val))
    end
  end
end
