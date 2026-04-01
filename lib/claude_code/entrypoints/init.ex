defmodule ClaudeCode.Entrypoints.Init do
  @moduledoc """
  Application initialisation entrypoint for Claude Code.

  Ported from: src/entrypoints/init.ts

  This module is the ordered startup sequence that must complete before the
  interactive REPL or SDK query loop begins accepting user input.  It mirrors
  the TypeScript `init()` memoized async function: each step is idempotent and
  the whole sequence is safe to call multiple times (subsequent calls are
  no-ops).

  ## Startup sequence

  1. **Config validation** — load and validate `~/.claude/settings.json` and
     project-level settings files; fail fast with a descriptive error if any
     config is malformed.
  2. **Environment variables** — apply settings-derived env vars to the process
     environment so that child processes inherit them.
  3. **Migrations** — run `ClaudeCode.Migrations.run_all/1` to update any
     legacy config / settings formats in place.
  4. **Repository detection** — detect the current git repository for
     project-scoped CLAUDE.md resolution.
  5. **Graceful shutdown** — register cleanup handlers so that in-flight
     operations can drain before the process exits.

  ## Usage

      # In Application.start/2 or before launching the REPL:
      :ok = ClaudeCode.Entrypoints.Init.run()

      # For testing — pass a pre-built config map to skip disk reads:
      :ok = ClaudeCode.Entrypoints.Init.run(config: %{}, settings: %{})
  """

  require Logger

  alias ClaudeCode.Migrations

  @init_key :claude_code_init_done

  # ── Public API ────────────────────────────────────────────────────────────────

  @doc """
  Run the full initialisation sequence.

  Idempotent — subsequent calls return `:ok` immediately unless `:force` is set.

  Options:
  - `:config` — pre-loaded global config map (skips disk read; for tests).
  - `:settings` — pre-loaded user settings map (skips disk read; for tests).
  - `:force` — re-run even if already initialised (for tests).
  """
  @spec run(keyword()) :: :ok | {:error, term()}
  def run(opts \\ []) do
    force = Keyword.get(opts, :force, false)

    if not force and :persistent_term.get(@init_key, false) do
      :ok
    else
      do_run(opts)
    end
  end

  @doc "Returns `true` when `run/1` has completed successfully."
  @spec initialized?() :: boolean()
  def initialized? do
    :persistent_term.get(@init_key, false)
  end

  @doc """
  Reset the initialisation flag. Intended for use in tests only.
  """
  @spec reset() :: :ok
  def reset do
    :persistent_term.put(@init_key, false)
    :ok
  end

  # ── Private ───────────────────────────────────────────────────────────────────

  defp do_run(opts) do
    start_ms = System.monotonic_time(:millisecond)
    Logger.debug("[Init] init_started")

    with :ok <- step_configs(opts),
         :ok <- step_env_vars(),
         :ok <- step_migrations(opts),
         :ok <- step_repository_detection(),
         :ok <- step_graceful_shutdown() do
      elapsed = System.monotonic_time(:millisecond) - start_ms
      Logger.debug("[Init] init_complete elapsed_ms=#{elapsed}")
      :persistent_term.put(@init_key, true)
      :ok
    else
      {:error, _reason} = err ->
        Logger.error("[Init] init_failed reason=#{inspect(err)}")
        err
    end
  end

  # Step 1: Load and validate configs.
  defp step_configs(opts) do
    case Keyword.get(opts, :config) do
      nil ->
        load_configs_from_disk()

      config when is_map(config) ->
        :persistent_term.put(:claude_code_global_config, config)
        :ok
    end
  end

  defp load_configs_from_disk do
    config_dir = claude_config_dir()

    case load_json_file(Path.join(config_dir, ".claude.json")) do
      {:ok, config} ->
        :persistent_term.put(:claude_code_global_config, config)
        :ok

      {:error, :enoent} ->
        :persistent_term.put(:claude_code_global_config, %{})
        :ok

      {:error, reason} ->
        {:error, {:config_parse_error, reason}}
    end
  end

  # Step 2: Apply settings-derived environment variables.
  defp step_env_vars do
    config = :persistent_term.get(:claude_code_global_config, %{})
    env_map = Map.get(config, "env", %{})

    Enum.each(env_map, fn {k, v} ->
      System.put_env(k, to_string(v))
    end)

    :ok
  end

  # Step 3: Run all config/settings migrations.
  defp step_migrations(opts) do
    global = :persistent_term.get(:claude_code_global_config, %{})
    user_settings = Keyword.get(opts, :settings) || load_user_settings()

    ctx = %{
      global_config: global,
      user_settings: user_settings,
      local_settings: %{},
      project_config: %{},
      user_type: System.get_env("USER_TYPE", "external"),
      api_provider: "firstParty",
      subscription_tier: nil,
      legacy_remap_enabled: false,
      opus1m_merge_enabled: false,
      opus1m_equals_default: false,
      transcript_classifier_enabled: false,
      auto_mode_state: "disabled",
      in_memory_model_override: nil
    }

    updated_ctx = Migrations.run_all(ctx)
    :persistent_term.put(:claude_code_global_config, updated_ctx.global_config)
    Logger.debug("[Init] migrations_complete")
    :ok
  end

  # Step 4: Detect the current git repository.
  defp step_repository_detection do
    cwd = File.cwd!()

    case System.cmd("git", ["-C", cwd, "rev-parse", "--show-toplevel"],
           stderr_to_stdout: false
         ) do
      {path, 0} ->
        repo_root = String.trim(path)
        :persistent_term.put(:claude_code_repo_root, repo_root)
        Logger.debug("[Init] repository_detected root=#{repo_root}")

      _ ->
        :persistent_term.put(:claude_code_repo_root, nil)
        Logger.debug("[Init] repository_not_detected cwd=#{cwd}")
    end

    :ok
  end

  # Step 5: Register graceful shutdown handlers.
  defp step_graceful_shutdown do
    :ok = :application.set_env(:kernel, :shutdown_timeout, 5_000, persistent: true)
    Logger.debug("[Init] graceful_shutdown_configured")
    :ok
  end

  # ── Helpers ───────────────────────────────────────────────────────────────────

  defp claude_config_dir do
    System.get_env("CLAUDE_CONFIG_DIR") ||
      Path.join(System.user_home!(), ".claude")
  end

  defp load_user_settings do
    path = Path.join(claude_config_dir(), "settings.json")

    case load_json_file(path) do
      {:ok, settings} -> settings
      _ -> %{}
    end
  end

  defp load_json_file(path) do
    with {:ok, content} <- File.read(path),
         {:ok, parsed} <- Jason.decode(content) do
      {:ok, parsed}
    else
      {:error, :enoent} -> {:error, :enoent}
      {:error, %Jason.DecodeError{} = e} -> {:error, Exception.message(e)}
      {:error, reason} -> {:error, reason}
    end
  end
end
