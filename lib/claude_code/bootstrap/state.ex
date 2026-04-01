defmodule ClaudeCode.Bootstrap.State do
  @moduledoc """
  Early-startup process-wide singleton state.

  Ported from: src/bootstrap/state.ts

  Holds mutable global state that must be readable from any module without
  going through the full application supervision tree. In TypeScript this was a
  plain module-level `let STATE` object mutated in-place. In Elixir it is an
  `Agent` started by `ClaudeCode.Application` before any other supervisor
  child, so reads and writes are safe from any process.

  ## Design notes

  The TS module is 1,758 lines and stores everything from the current working
  directory and session ID to telemetry meters and GrowthBook cache.  Only the
  fields that are actually *read* by ported Elixir modules are included here;
  the rest are noted as "omitted – UI/telemetry/internal-only" to keep the
  surface small and auditable.

  Included fields
  ---------------
  * `original_cwd` / `cwd`            – filesystem paths
  * `project_root`                    – stable project identity path
  * `session_id`                      – UUID string for the current session
  * `parent_session_id`               – lineage tracking (plan mode etc.)
  * `is_interactive`                  – whether a TTY is attached
  * `is_remote_mode`                  – `--remote` flag
  * `main_thread_agent_type`          – agent type string for hooks
  * `allowed_channels`                – channel allow-list entries
  * `has_dev_channels`                – dev-channel flag
  * `session_trust_accepted`          – user accepted trust dialog
  * `stats_store`                     – optional stats observer reference
  * `slow_operations`                 – recent slow-op tracking list (ant-only)
  * `system_prompt_section_cache`     – memoised section strings
  * `last_emitted_date`               – midnight-change detection
  * `additional_dirs_for_claude_md`   – extra dirs for CLAUDE.md search
  * `prompt_cache_1h_allowlist`       – 1-hour prompt-cache allowlist
  * `prompt_cache_1h_eligible`        – whether session is cache-eligible
  * `last_interaction_time`           – epoch ms of last user message
  * `prompt_id`                       – per-prompt UUID for analytics

  Omitted (UI / telemetry / ant-internal)
  ----------------------------------------
  * Meter / LoggerProvider / TracerProvider / MeterProvider references
  * `agentColorMap` / `agentColorIndex` – handled by AgentColorManager GenServer
  * `lastAPIRequest` / `lastAPIRequestMessages` / `lastClassifierRequests`
  * `invokedSkills` / `backgroundAgentSkills`          – skill-invocation tracking
  * `betaHeaderLatches` (`afkMode`, `fastMode`, etc.)  – API header state
  * `totalCostUSD` and other cost counters             – CostTracker owns these
  * `modelUsage` / `modelStrings`                      – QueryEngine / config
  * `mainLoopModelOverride` / `initialMainLoopModel`   – config layer
  * `flagSettingsPath` / `flagSettingsInline`          – CLI flag overrides
  * `sessionIngressToken` / `oauthTokenFromFd` etc.   – auth layer
  """

  use Agent

  import Bitwise

  require Logger

  # ── Channel entry type ─────────────────────────────────────────────────────

  @typedoc """
  An entry in the allowed-channels list.

  Mirrors the TypeScript discriminated union:
  ```
  | { kind: 'plugin'; name: string; marketplace: string; dev?: boolean }
  | { kind: 'server'; name: string; dev?: boolean }
  ```
  """
  @type channel_entry ::
          %{kind: :plugin, name: String.t(), marketplace: String.t(), dev: boolean()}
          | %{kind: :server, name: String.t(), dev: boolean()}

  @typedoc "Slow-operation entry (ant-only dev bar)."
  @type slow_operation :: %{operation: String.t(), duration_ms: non_neg_integer(), timestamp: integer()}

  # ── Initial state ─────────────────────────────────────────────────────────

  @type t :: %{
          original_cwd: String.t(),
          cwd: String.t(),
          project_root: String.t(),
          session_id: String.t(),
          parent_session_id: String.t() | nil,
          is_interactive: boolean(),
          is_remote_mode: boolean(),
          main_thread_agent_type: String.t() | nil,
          allowed_channels: [channel_entry()],
          has_dev_channels: boolean(),
          session_trust_accepted: boolean(),
          stats_store: (String.t(), number() -> :ok) | nil,
          slow_operations: [slow_operation()],
          system_prompt_section_cache: %{optional(String.t()) => String.t() | nil},
          last_emitted_date: String.t() | nil,
          additional_dirs_for_claude_md: [String.t()],
          prompt_cache_1h_allowlist: [String.t()] | nil,
          prompt_cache_1h_eligible: boolean() | nil,
          last_interaction_time: integer(),
          prompt_id: String.t() | nil
        }

  defp initial_state do
    wd = File.cwd!()

    %{
      original_cwd: wd,
      cwd: wd,
      project_root: wd,
      session_id: generate_session_id(),
      parent_session_id: nil,
      is_interactive: false,
      is_remote_mode: false,
      main_thread_agent_type: nil,
      allowed_channels: [],
      has_dev_channels: false,
      session_trust_accepted: false,
      stats_store: nil,
      slow_operations: [],
      system_prompt_section_cache: %{},
      last_emitted_date: nil,
      additional_dirs_for_claude_md: [],
      prompt_cache_1h_allowlist: nil,
      prompt_cache_1h_eligible: nil,
      last_interaction_time: System.system_time(:millisecond),
      prompt_id: nil
    }
  end

  # ── Lifecycle ─────────────────────────────────────────────────────────────

  @spec start_link(keyword()) :: Agent.on_start()
  def start_link(opts \\ []) do
    Agent.start_link(fn -> initial_state() end, Keyword.merge([name: __MODULE__], opts))
  end

  # ── CWD ───────────────────────────────────────────────────────────────────

  @doc "Returns the current working directory."
  @spec get_cwd() :: String.t()
  def get_cwd, do: Agent.get(__MODULE__, & &1.cwd)

  @doc "Sets the current working directory."
  @spec set_cwd(String.t()) :: :ok
  def set_cwd(path), do: Agent.update(__MODULE__, &Map.put(&1, :cwd, path))

  @doc "Returns the original working directory (set at startup, never changes)."
  @spec get_original_cwd() :: String.t()
  def get_original_cwd, do: Agent.get(__MODULE__, & &1.original_cwd)

  @doc "Sets the original CWD (called once when a worktree session is started)."
  @spec set_original_cwd(String.t()) :: :ok
  def set_original_cwd(path), do: Agent.update(__MODULE__, &Map.put(&1, :original_cwd, path))

  # ── Project root ──────────────────────────────────────────────────────────

  @doc "Returns the stable project root (used for identity: skills, history, sessions)."
  @spec get_project_root() :: String.t()
  def get_project_root, do: Agent.get(__MODULE__, & &1.project_root)

  @doc "Sets the project root. Called once at startup (or on --worktree)."
  @spec set_project_root(String.t()) :: :ok
  def set_project_root(path), do: Agent.update(__MODULE__, &Map.put(&1, :project_root, path))

  # ── Session ID ────────────────────────────────────────────────────────────

  @doc "Returns the session ID UUID string."
  @spec get_session_id() :: String.t()
  def get_session_id, do: Agent.get(__MODULE__, & &1.session_id)

  @doc "Switches to a new session ID. Used when `--resume <custom_id>` is passed."
  @spec switch_session(String.t()) :: :ok
  def switch_session(new_id), do: Agent.update(__MODULE__, &Map.put(&1, :session_id, new_id))

  @doc "Returns the parent session ID, or `nil` if this is a top-level session."
  @spec get_parent_session_id() :: String.t() | nil
  def get_parent_session_id, do: Agent.get(__MODULE__, & &1.parent_session_id)

  @doc "Sets the parent session ID."
  @spec set_parent_session_id(String.t() | nil) :: :ok
  def set_parent_session_id(id),
    do: Agent.update(__MODULE__, &Map.put(&1, :parent_session_id, id))

  # ── Interactive flag ──────────────────────────────────────────────────────

  @doc "Returns `true` when a TTY is attached (interactive mode)."
  @spec get_is_non_interactive_session() :: boolean()
  def get_is_non_interactive_session, do: not Agent.get(__MODULE__, & &1.is_interactive)

  @doc "Sets whether the session is interactive."
  @spec set_is_interactive(boolean()) :: :ok
  def set_is_interactive(value),
    do: Agent.update(__MODULE__, &Map.put(&1, :is_interactive, value))

  # ── Remote mode ───────────────────────────────────────────────────────────

  @doc "Returns `true` when running in `--remote` mode."
  @spec get_is_remote_mode() :: boolean()
  def get_is_remote_mode, do: Agent.get(__MODULE__, & &1.is_remote_mode)

  @doc "Sets remote-mode flag."
  @spec set_is_remote_mode(boolean()) :: :ok
  def set_is_remote_mode(value),
    do: Agent.update(__MODULE__, &Map.put(&1, :is_remote_mode, value))

  # ── Main-thread agent type ────────────────────────────────────────────────

  @doc "Returns the main thread's agent type string, if set."
  @spec get_main_thread_agent_type() :: String.t() | nil
  def get_main_thread_agent_type, do: Agent.get(__MODULE__, & &1.main_thread_agent_type)

  @doc "Sets the main thread's agent type (used by hooks to distinguish subagent calls)."
  @spec set_main_thread_agent_type(String.t() | nil) :: :ok
  def set_main_thread_agent_type(type),
    do: Agent.update(__MODULE__, &Map.put(&1, :main_thread_agent_type, type))

  # ── Allowed channels ──────────────────────────────────────────────────────

  @doc "Returns the list of allowed channel entries."
  @spec get_allowed_channels() :: [channel_entry()]
  def get_allowed_channels, do: Agent.get(__MODULE__, & &1.allowed_channels)

  @doc "Sets the allowed channels list."
  @spec set_allowed_channels([channel_entry()]) :: :ok
  def set_allowed_channels(entries),
    do: Agent.update(__MODULE__, &Map.put(&1, :allowed_channels, entries))

  @doc "Returns `true` when any dev-channel was loaded via `--dangerously-load-development-channels`."
  @spec get_has_dev_channels() :: boolean()
  def get_has_dev_channels, do: Agent.get(__MODULE__, & &1.has_dev_channels)

  @doc "Sets the has-dev-channels flag."
  @spec set_has_dev_channels(boolean()) :: :ok
  def set_has_dev_channels(value),
    do: Agent.update(__MODULE__, &Map.put(&1, :has_dev_channels, value))

  # ── Session trust ─────────────────────────────────────────────────────────

  @doc "Returns `true` when the user accepted the trust dialog this session."
  @spec get_session_trust_accepted() :: boolean()
  def get_session_trust_accepted, do: Agent.get(__MODULE__, & &1.session_trust_accepted)

  @doc "Marks the trust dialog as accepted."
  @spec set_session_trust_accepted(boolean()) :: :ok
  def set_session_trust_accepted(value),
    do: Agent.update(__MODULE__, &Map.put(&1, :session_trust_accepted, value))

  # ── Stats store ───────────────────────────────────────────────────────────

  @doc "Returns the stats observer callback, or `nil` if not set."
  @spec get_stats_store() :: (String.t(), number() -> :ok) | nil
  def get_stats_store, do: Agent.get(__MODULE__, & &1.stats_store)

  @doc "Sets the stats observer."
  @spec set_stats_store((String.t(), number() -> :ok) | nil) :: :ok
  def set_stats_store(store),
    do: Agent.update(__MODULE__, &Map.put(&1, :stats_store, store))

  # ── Slow operations (ant-only) ────────────────────────────────────────────

  @max_slow_ops 10
  @slow_op_ttl_ms 10_000

  @doc """
  Records a slow operation for the dev bar indicator.

  Only tracked when `USER_TYPE=ant`. Editor prompting sessions
  (`claude-prompt-*` via `exec`) are always skipped.
  """
  @spec add_slow_operation(String.t(), non_neg_integer()) :: :ok
  def add_slow_operation(operation, duration_ms) do
    if System.get_env("USER_TYPE") == "ant" and
         not (String.contains?(operation, "exec") and
                String.contains?(operation, "claude-prompt-")) do
      now = System.system_time(:millisecond)
      entry = %{operation: operation, duration_ms: duration_ms, timestamp: now}

      Agent.update(__MODULE__, fn state ->
        fresh =
          state.slow_operations
          |> Enum.filter(&(now - &1.timestamp < @slow_op_ttl_ms))
          |> then(&(&1 ++ [entry]))
          |> Enum.take(-@max_slow_ops)

        Map.put(state, :slow_operations, fresh)
      end)
    else
      :ok
    end
  end

  @doc "Returns currently-fresh slow operations."
  @spec get_slow_operations() :: [slow_operation()]
  def get_slow_operations do
    now = System.system_time(:millisecond)

    Agent.get(__MODULE__, fn state ->
      Enum.filter(state.slow_operations, &(now - &1.timestamp < @slow_op_ttl_ms))
    end)
  end

  # ── System prompt section cache ───────────────────────────────────────────

  @doc "Returns the full system-prompt-section cache map."
  @spec get_system_prompt_section_cache() :: %{optional(String.t()) => String.t() | nil}
  def get_system_prompt_section_cache,
    do: Agent.get(__MODULE__, & &1.system_prompt_section_cache)

  @doc "Inserts or overwrites a single entry in the section cache."
  @spec set_system_prompt_section_cache_entry(String.t(), String.t() | nil) :: :ok
  def set_system_prompt_section_cache_entry(name, value) do
    Agent.update(__MODULE__, fn state ->
      Map.update!(state, :system_prompt_section_cache, &Map.put(&1, name, value))
    end)
  end

  @doc "Clears the entire section cache."
  @spec clear_system_prompt_section_state() :: :ok
  def clear_system_prompt_section_state do
    Agent.update(__MODULE__, &Map.put(&1, :system_prompt_section_cache, %{}))
  end

  # ── Last-emitted date ─────────────────────────────────────────────────────

  @doc "Returns the date string of the last emitted date separator, or `nil`."
  @spec get_last_emitted_date() :: String.t() | nil
  def get_last_emitted_date, do: Agent.get(__MODULE__, & &1.last_emitted_date)

  @doc "Sets the last-emitted date string."
  @spec set_last_emitted_date(String.t() | nil) :: :ok
  def set_last_emitted_date(date),
    do: Agent.update(__MODULE__, &Map.put(&1, :last_emitted_date, date))

  # ── Additional directories for CLAUDE.md ──────────────────────────────────

  @doc "Returns extra directories searched for CLAUDE.md files."
  @spec get_additional_directories_for_claude_md() :: [String.t()]
  def get_additional_directories_for_claude_md,
    do: Agent.get(__MODULE__, & &1.additional_dirs_for_claude_md)

  @doc "Sets the extra CLAUDE.md search directories."
  @spec set_additional_directories_for_claude_md([String.t()]) :: :ok
  def set_additional_directories_for_claude_md(dirs),
    do: Agent.update(__MODULE__, &Map.put(&1, :additional_dirs_for_claude_md, dirs))

  # ── Prompt cache allowlist ────────────────────────────────────────────────

  @doc "Returns the 1-hour prompt cache allowlist, or `nil` if not set."
  @spec get_prompt_cache_1h_allowlist() :: [String.t()] | nil
  def get_prompt_cache_1h_allowlist,
    do: Agent.get(__MODULE__, & &1.prompt_cache_1h_allowlist)

  @doc "Sets the 1-hour prompt cache allowlist."
  @spec set_prompt_cache_1h_allowlist([String.t()] | nil) :: :ok
  def set_prompt_cache_1h_allowlist(allowlist),
    do: Agent.update(__MODULE__, &Map.put(&1, :prompt_cache_1h_allowlist, allowlist))

  @doc "Returns whether the session is eligible for 1-hour prompt caching."
  @spec get_prompt_cache_1h_eligible() :: boolean() | nil
  def get_prompt_cache_1h_eligible,
    do: Agent.get(__MODULE__, & &1.prompt_cache_1h_eligible)

  @doc "Sets whether the session is eligible for 1-hour prompt caching."
  @spec set_prompt_cache_1h_eligible(boolean() | nil) :: :ok
  def set_prompt_cache_1h_eligible(eligible),
    do: Agent.update(__MODULE__, &Map.put(&1, :prompt_cache_1h_eligible, eligible))

  # ── Last interaction time ─────────────────────────────────────────────────

  @doc "Returns the epoch-ms timestamp of the last user interaction."
  @spec get_last_interaction_time() :: integer()
  def get_last_interaction_time, do: Agent.get(__MODULE__, & &1.last_interaction_time)

  @doc "Updates the last-interaction timestamp to now."
  @spec update_last_interaction_time() :: :ok
  def update_last_interaction_time do
    Agent.update(__MODULE__, fn state ->
      Map.put(state, :last_interaction_time, System.system_time(:millisecond))
    end)
  end

  # ── Prompt ID ─────────────────────────────────────────────────────────────

  @doc "Returns the current per-prompt ID string, or `nil`."
  @spec get_prompt_id() :: String.t() | nil
  def get_prompt_id, do: Agent.get(__MODULE__, & &1.prompt_id)

  @doc "Sets the per-prompt ID."
  @spec set_prompt_id(String.t() | nil) :: :ok
  def set_prompt_id(id), do: Agent.update(__MODULE__, &Map.put(&1, :prompt_id, id))

  # ── Private helpers ───────────────────────────────────────────────────────

  defp generate_session_id do
    # Use a UUID-like format consistent with the TS source (randomUUID).
    # Elixir stdlib provides :crypto.strong_rand_bytes; format as UUID v4.
    <<a::32, b::16, _::4, c::12, _::2, d::30, e::32>> =
      :crypto.strong_rand_bytes(16)

    :io_lib.format(
      "~8.16.0b-~4.16.0b-4~3.16.0b-~2.16.0b~4.16.0b-~8.16.0b~4.16.0b",
      [a, b, c, Bitwise.bsr(d, 28) ||| 0x80, Bitwise.band(d, 0x0FFFFFFF), e, 0]
    )
    |> IO.iodata_to_binary()
  rescue
    _ -> System.unique_integer([:positive]) |> to_string()
  end
end
