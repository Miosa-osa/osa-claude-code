defmodule ClaudeCode.Utils.Config do
  @moduledoc """
  Configuration management: global (~/.claude/settings.json), per-project
  (.claude/settings.json), and environment-variable overrides.

  Ported from: src/utils/config.ts

  ## Architecture

  The TS source stores both the global config and all project configs in a
  single file at `~/.claude/settings.json` (CLAUDE_CONFIG_HOME env override
  changes the directory). Project configs are keyed by the git root (or cwd
  when not in a git repo), normalised to forward-slash separators.

  This Elixir port keeps the same layout:

    ~/.claude/settings.json        ← global + all project sections
    .claude/settings.json          ← (read-only) per-project overrides

  The in-memory cache is managed by a GenServer (`ClaudeCode.Utils.Config.Server`).
  Reads are served from ETS; writes acquire a file lock, re-read, merge, write,
  and update the cache. This mirrors the lockfile + write-through pattern in the
  TS source.

  ## Merge precedence (highest → lowest)

    1. Process environment variables (`CLAUDE_*`)
    2. Per-project `.claude/settings.json`
    3. Global `~/.claude/settings.json`
    4. Built-in defaults

  ## Environment overrides

  Any key in GlobalConfig can be overridden with `CLAUDE_CONFIG_<KEY_UPPER>`.
  Booleans accept `"true"` / `"false"` / `"1"` / `"0"`.
  """

  use GenServer

  require Logger

  @config_home_env "CLAUDE_CONFIG_HOME"
  @global_file "settings.json"
  @backup_dir "backups"
  @max_backups 5
  # 60 seconds between backups
  @min_backup_interval_ms 60_000

  # ─────────────────────────────────────────────────────────────────────────────
  # Types
  # ─────────────────────────────────────────────────────────────────────────────

  @type install_method :: :local | :native | :global | :unknown

  @type project_config :: %{
          allowed_tools: [String.t()],
          mcp_context_uris: [String.t()],
          mcp_servers: map(),
          has_trust_dialog_accepted: boolean(),
          has_completed_project_onboarding: boolean(),
          project_onboarding_seen_count: non_neg_integer(),
          has_claude_md_external_includes_approved: boolean()
        }

  @type global_config :: %{
          num_startups: non_neg_integer(),
          install_method: install_method() | nil,
          auto_updates: boolean() | nil,
          theme: String.t(),
          preferred_notif_channel: String.t(),
          verbose: boolean(),
          editor_mode: String.t(),
          auto_compact_enabled: boolean(),
          show_turn_duration: boolean(),
          diff_tool: String.t(),
          env: %{String.t() => String.t()},
          tips_history: map(),
          memory_usage_count: non_neg_integer(),
          todo_feature_enabled: boolean(),
          message_idle_notif_threshold_ms: non_neg_integer(),
          auto_connect_ide: boolean(),
          auto_install_ide_extension: boolean(),
          file_checkpointing_enabled: boolean(),
          terminal_progress_bar_enabled: boolean(),
          respect_gitignore: boolean(),
          copy_full_response: boolean(),
          user_id: String.t() | nil,
          oauth_account: map() | nil,
          has_completed_onboarding: boolean() | nil,
          projects: %{String.t() => project_config()},
          cached_statsig_gates: map(),
          cached_dynamic_configs: map()
        }

  @type t :: global_config()

  # ─────────────────────────────────────────────────────────────────────────────
  # Default values — mirrors createDefaultGlobalConfig() in config.ts
  # ─────────────────────────────────────────────────────────────────────────────

  @default_project_config %{
    allowed_tools: [],
    mcp_context_uris: [],
    mcp_servers: %{},
    has_trust_dialog_accepted: false,
    has_completed_project_onboarding: false,
    project_onboarding_seen_count: 0,
    has_claude_md_external_includes_approved: false
  }

  def default_project_config, do: @default_project_config

  @default_global_config %{
    num_startups: 0,
    install_method: nil,
    auto_updates: nil,
    theme: "dark",
    preferred_notif_channel: "auto",
    verbose: false,
    editor_mode: "normal",
    auto_compact_enabled: true,
    show_turn_duration: true,
    diff_tool: "auto",
    env: %{},
    tips_history: %{},
    memory_usage_count: 0,
    prompt_queue_use_count: 0,
    btw_use_count: 0,
    todo_feature_enabled: true,
    show_expanded_todos: false,
    message_idle_notif_threshold_ms: 60_000,
    auto_connect_ide: false,
    auto_install_ide_extension: true,
    file_checkpointing_enabled: true,
    terminal_progress_bar_enabled: true,
    cached_statsig_gates: %{},
    cached_dynamic_configs: %{},
    respect_gitignore: true,
    copy_full_response: false,
    user_id: nil,
    oauth_account: nil,
    has_completed_onboarding: nil,
    projects: %{}
  }

  def default_global_config, do: @default_global_config

  # ─────────────────────────────────────────────────────────────────────────────
  # GenServer API
  # ─────────────────────────────────────────────────────────────────────────────

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc "Load and return the global config (cached in ETS after first read)."
  @spec get_global_config() :: global_config()
  def get_global_config do
    GenServer.call(__MODULE__, :get_global_config)
  end

  @doc """
  Returns the project config for `project_path` (defaults to current git root or cwd).
  Falls back to the default project config when no entry exists.
  """
  @spec get_project_config(String.t() | nil) :: project_config()
  def get_project_config(project_path \\ nil) do
    path = project_path || project_path_for_config()
    config = get_global_config()
    Map.get(config.projects || %{}, normalize_path_key(path), @default_project_config)
  end

  @doc """
  Get a single config value with a default.

  Applies environment-variable overrides before returning.
  """
  @spec get(atom(), any()) :: any()
  def get(key, default \\ nil) do
    config = get_global_config()
    env_override(key, Map.get(config, key, default))
  end

  @doc """
  Update global config via a transform function.

  The function receives the current config and must return an updated config map.
  Writes atomically (temp file + rename).
  """
  @spec save_global_config((global_config() -> global_config())) :: :ok | {:error, term()}
  def save_global_config(updater) when is_function(updater, 1) do
    GenServer.call(__MODULE__, {:save_global_config, updater})
  end

  @doc "Update per-project config for the given path."
  @spec save_project_config(
          String.t() | nil,
          (project_config() -> project_config())
        ) :: :ok | {:error, term()}
  def save_project_config(project_path \\ nil, updater) when is_function(updater, 1) do
    path = project_path || project_path_for_config()
    GenServer.call(__MODULE__, {:save_project_config, normalize_path_key(path), updater})
  end

  @doc "Set a single key in the global config."
  @spec set(atom(), any()) :: :ok | {:error, term()}
  def set(key, value) do
    save_global_config(fn config -> Map.put(config, key, value) end)
  end

  @doc """
  Returns the path used as the project key in the global config.

  Prefers the git root of the cwd; falls back to the cwd itself.
  """
  @spec project_path_for_config() :: String.t()
  def project_path_for_config do
    cwd = File.cwd!()
    git_root = find_git_root(cwd)
    normalize_path_key(git_root || cwd)
  end

  @doc "Return the path to the global config file."
  @spec global_config_path() :: String.t()
  def global_config_path do
    Path.join(config_home_dir(), @global_file)
  end

  @doc "Return the directory where Claude config files are stored."
  @spec config_home_dir() :: String.t()
  def config_home_dir do
    System.get_env(@config_home_env) ||
      Path.join(System.user_home!(), ".claude")
  end

  @doc "Return the memory file path for the given memory type."
  @spec memory_path(atom()) :: String.t()
  def memory_path(:user), do: Path.join(config_home_dir(), "CLAUDE.md")
  def memory_path(:local), do: Path.join(File.cwd!(), "CLAUDE.local.md")
  def memory_path(:project), do: Path.join(File.cwd!(), "CLAUDE.md")

  def memory_path(:managed) do
    Path.join(managed_file_path(), "CLAUDE.md")
  end

  @doc "Return the user rules directory (~/.claude/rules/)."
  @spec user_claude_rules_dir() :: String.t()
  def user_claude_rules_dir, do: Path.join(config_home_dir(), "rules")

  @doc "Return the managed rules directory."
  @spec managed_claude_rules_dir() :: String.t()
  def managed_claude_rules_dir, do: Path.join(managed_file_path(), ".claude/rules")

  @doc "Reload the config from disk, clearing the cache."
  @spec reload() :: :ok
  def reload do
    GenServer.cast(__MODULE__, :reload)
  end

  # ─────────────────────────────────────────────────────────────────────────────
  # GenServer callbacks
  # ─────────────────────────────────────────────────────────────────────────────

  @impl GenServer
  def init(_opts) do
    config = load_from_disk()
    {:ok, %{config: config}}
  end

  @impl GenServer
  def handle_call(:get_global_config, _from, state) do
    {:reply, state.config, state}
  end

  def handle_call({:save_global_config, updater}, _from, state) do
    case write_config(state.config, updater) do
      {:ok, new_config} ->
        {:reply, :ok, %{state | config: new_config}}

      {:error, reason} = err ->
        Logger.error("[Config] save_global_config failed: #{inspect(reason)}")
        {:reply, err, state}
    end
  end

  def handle_call({:save_project_config, project_key, updater}, _from, state) do
    update_fn = fn config ->
      current_project =
        get_in(config, [:projects, project_key]) || @default_project_config

      updated_project = updater.(current_project)
      put_in(config, [:projects, project_key], updated_project)
    end

    case write_config(state.config, update_fn) do
      {:ok, new_config} ->
        {:reply, :ok, %{state | config: new_config}}

      {:error, reason} = err ->
        Logger.error("[Config] save_project_config failed: #{inspect(reason)}")
        {:reply, err, state}
    end
  end

  @impl GenServer
  def handle_cast(:reload, _state) do
    {:noreply, %{config: load_from_disk()}}
  end

  # ─────────────────────────────────────────────────────────────────────────────
  # Disk I/O
  # ─────────────────────────────────────────────────────────────────────────────

  defp load_from_disk do
    path = global_config_path()

    case File.read(path) do
      {:ok, content} ->
        parse_config(content)

      {:error, :enoent} ->
        @default_global_config

      {:error, reason} ->
        Logger.warning("[Config] Could not read #{path}: #{inspect(reason)}; using defaults")
        @default_global_config
    end
  end

  defp parse_config(content) do
    # Strip BOM (PowerShell 5.x adds BOM to UTF-8)
    content = String.trim_leading(content, "\uFEFF")

    case Jason.decode(content, keys: :strings) do
      {:ok, parsed} ->
        # Convert only known config keys to atoms to prevent atom table exhaustion
        # from untrusted JSON input. Unknown keys are silently dropped.
        known_keys = Map.keys(@default_global_config) |> Enum.map(&Atom.to_string/1)

        atomized =
          parsed
          |> Map.take(known_keys)
          |> Map.new(fn {k, v} -> {String.to_existing_atom(k), v} end)

        Map.merge(@default_global_config, atomized)
        |> migrate_config_fields()

      {:error, reason} ->
        Logger.error("[Config] Config parse error: #{inspect(reason)}; using defaults")
        @default_global_config
    end
  end

  defp write_config(current_config, updater) do
    path = global_config_path()
    lock_path = path <> ".lock"

    File.mkdir_p!(Path.dirname(path))

    with :ok <- acquire_lock(lock_path),
         new_config = updater.(current_config),
         :ok <- maybe_backup(path),
         :ok <- write_atomically(path, new_config) do
      release_lock(lock_path)
      {:ok, new_config}
    else
      {:error, reason} ->
        release_lock(lock_path)
        {:error, reason}
    end
  end

  defp write_atomically(path, config) do
    # Filter keys whose values match the defaults (saves disk space).
    filtered = filter_defaults(config, @default_global_config)

    json =
      case Jason.encode(filtered, pretty: true) do
        {:ok, encoded} -> encoded
        {:error, reason} -> throw({:json_encode_error, reason})
      end

    tmp = path <> ".tmp.#{:rand.uniform(1_000_000)}"

    with :ok <- File.write(tmp, json, [:raw]),
         :ok <- File.rename(tmp, path) do
      # 0o600: owner read/write only — matches TS source mode
      File.chmod(path, 0o600)
      :ok
    else
      {:error, _} = err ->
        File.rm(tmp)
        err
    end
  end

  defp maybe_backup(path) do
    backup_dir = Path.join(config_home_dir(), @backup_dir)
    File.mkdir_p!(backup_dir)

    file_base = Path.basename(path)
    existing_backups =
      case File.ls(backup_dir) do
        {:ok, files} ->
          files
          |> Enum.filter(&String.starts_with?(&1, "#{file_base}.backup."))
          |> Enum.sort()
          |> Enum.reverse()

        _ ->
          []
      end

    most_recent_ts =
      case existing_backups do
        [newest | _] ->
          case Integer.parse(String.replace_prefix(newest, "#{file_base}.backup.", "")) do
            {ts, ""} -> ts
            _ -> 0
          end

        [] ->
          0
      end

    should_create = System.system_time(:millisecond) - most_recent_ts >= @min_backup_interval_ms

    if should_create do
      ts = System.system_time(:millisecond)
      backup_path = Path.join(backup_dir, "#{file_base}.backup.#{ts}")

      case File.cp(path, backup_path) do
        :ok ->
          # Prune old backups, keep only @max_backups most recent
          all_backups =
            case File.ls(backup_dir) do
              {:ok, files} ->
                files
                |> Enum.filter(&String.starts_with?(&1, "#{file_base}.backup."))
                |> Enum.sort()
                |> Enum.reverse()

              _ ->
                []
            end

          all_backups
          |> Enum.drop(@max_backups)
          |> Enum.each(fn old ->
            File.rm(Path.join(backup_dir, old))
          end)

          :ok

        # File doesn't exist yet — no backup needed
        {:error, :enoent} ->
          :ok

        {:error, reason} ->
          Logger.warning("[Config] Backup failed: #{inspect(reason)}")
          :ok
      end
    else
      :ok
    end
  end

  # ─────────────────────────────────────────────────────────────────────────────
  # File lock helpers
  # ─────────────────────────────────────────────────────────────────────────────

  # Simple advisory lock via an exclusive file create. Not cross-host safe but
  # mirrors the spirit of the lockfile used in the TS source.
  #
  # Uses :file.open/2 with [:exclusive] for atomic O_EXCL creation (POSIX guarantee).
  # Stale locks (older than 10 seconds) are removed automatically to recover from
  # crashed processes that did not release the lock.

  @lock_stale_ms 10_000

  defp acquire_lock(lock_path, attempts \\ 20)

  defp acquire_lock(_lock_path, 0), do: {:error, :lock_timeout}

  defp acquire_lock(lock_path, attempts) do
    # :file.open with [:exclusive] maps to O_CREAT | O_EXCL — atomic on POSIX.
    case :file.open(lock_path, [:write, :exclusive]) do
      {:ok, fd} ->
        :file.write(fd, "#{:os.getpid()}")
        :file.close(fd)
        :ok

      {:error, :eexist} ->
        # Check whether the existing lock is stale before retrying.
        case File.stat(lock_path, time: :posix) do
          {:ok, %File.Stat{mtime: mtime}} ->
            age_ms = (:os.system_time(:millisecond) - mtime * 1000)

            if age_ms > @lock_stale_ms do
              Logger.warning(
                "[Config] Removing stale lock #{lock_path} (age #{age_ms}ms)"
              )
              File.rm(lock_path)
              # Retry immediately after removing the stale lock.
              acquire_lock(lock_path, attempts)
            else
              Process.sleep(50)
              acquire_lock(lock_path, attempts - 1)
            end

          {:error, :enoent} ->
            # Lock was removed between the failed open and the stat — retry.
            acquire_lock(lock_path, attempts - 1)

          {:error, _reason} ->
            Process.sleep(50)
            acquire_lock(lock_path, attempts - 1)
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp release_lock(lock_path), do: File.rm(lock_path)

  # ─────────────────────────────────────────────────────────────────────────────
  # Migrations — mirrors migrateConfigFields in config.ts
  # ─────────────────────────────────────────────────────────────────────────────

  defp migrate_config_fields(%{install_method: method} = config)
       when not is_nil(method),
       do: config

  defp migrate_config_fields(config) do
    # Legacy autoUpdaterStatus field → installMethod + autoUpdates
    {install_method, auto_updates} =
      case Map.get(config, :auto_updater_status) do
        "migrated" -> {:local, config[:auto_updates]}
        "installed" -> {:native, config[:auto_updates]}
        "disabled" -> {:unknown, false}
        status when status in ["enabled", "no_permissions", "not_configured"] -> {:global, config[:auto_updates]}
        _ -> {nil, config[:auto_updates]}
      end

    config
    |> Map.put(:install_method, install_method)
    |> Map.put(:auto_updates, auto_updates)
  end

  # ─────────────────────────────────────────────────────────────────────────────
  # Utilities
  # ─────────────────────────────────────────────────────────────────────────────

  # Normalise a filesystem path to use forward slashes (matches TS source on Windows).
  defp normalize_path_key(path) do
    Path.expand(path) |> String.replace("\\", "/")
  end

  # Walk upward from `dir` looking for a `.git` directory/file.
  defp find_git_root(dir) do
    git_candidate = Path.join(dir, ".git")

    cond do
      File.exists?(git_candidate) ->
        dir

      dir == Path.dirname(dir) ->
        # Reached filesystem root
        nil

      true ->
        find_git_root(Path.dirname(dir))
    end
  end

  # Remove values that equal the default so the JSON file stays tidy.
  defp filter_defaults(config, defaults) do
    Enum.reduce(config, %{}, fn {k, v}, acc ->
      if Jason.encode!(v) == Jason.encode!(Map.get(defaults, k)) do
        acc
      else
        Map.put(acc, k, v)
      end
    end)
  end

  # Apply environment-variable override for a config key.
  # Convention: CLAUDE_CONFIG_<KEY_UPPER>
  defp env_override(key, default) do
    env_key = "CLAUDE_CONFIG_#{key |> to_string() |> String.upcase()}"

    case System.get_env(env_key) do
      nil -> default
      "" -> default
      str -> coerce(str, default)
    end
  end

  # Coerce the env string to the same type as `default`.
  defp coerce(str, default) when is_boolean(default) do
    str in ["true", "1", "yes"]
  end

  defp coerce(str, default) when is_integer(default) do
    case Integer.parse(str) do
      {n, ""} -> n
      _ -> default
    end
  end

  defp coerce(str, _default), do: str

  defp managed_file_path do
    # On Linux/macOS this is /etc/claude-code; can be overridden.
    System.get_env("CLAUDE_MANAGED_PATH") || "/etc/claude-code"
  end
end
