defmodule ClaudeCode.Features.Flags do
  @moduledoc """
  Feature flag system for ClaudeCode.

  Mirrors the 88 compile-time `feature('FLAG')` calls in the original TypeScript
  source, translated into a runtime-configurable system.  Because Elixir uses
  pattern matching and not conditional compilation, all flags are always present
  in the binary — the runtime check is simply an ETS/Application.env lookup.

  ## Default state

  54 of the 88 flags that the free-code FEATURES.md audit confirmed bundle
  cleanly in the reference snapshot are enabled by default.  The remaining 34
  that still depended on missing native modules, external `@ant/*` packages, or
  unimplemented subsystems default to disabled.  They can be individually
  re-enabled via Application config once the backing implementation is in place.

  ## Configuration

  Override any flag in `config/config.exs`:

      config :claude_code, :features,
        ultrathink: true,
        chicago_mcp: false

  Or at runtime (not persistent across restarts):

      ClaudeCode.Features.Flags.enable(:ultrathink)
      ClaudeCode.Features.Flags.disable(:kairos)

  ## Checking a flag

      if ClaudeCode.Features.Flags.enabled?(:extract_memories) do
        # run extraction
      end

  ## Flag inventory

  Each flag is listed with its default state and the FEATURES.md category it
  belongs to.  Flags from the "Broken / Large Missing Subsystems" group default
  to false; flags from "Working Experimental Features" and "Bundle-Clean Support
  Flags" default to true.

  The ETS table `:claude_code_features` stores `{flag :: atom, boolean}` rows.
  It is created (or reused) lazily on the first call to `enabled?/1`.
  """

  @table :claude_code_features

  # ---------------------------------------------------------------------------
  # Flag definitions
  # ---------------------------------------------------------------------------
  # Format: {atom, default :: boolean, description :: string}
  #
  # Categorised as in FEATURES.md.  Flags are alphabetically sorted within each
  # category for maintainability.

  @flags [
    # ── Working Experimental: Interaction and UI ─────────────────────────────
    {:away_summary, true, "Away-from-keyboard summary behavior in REPL"},
    {:history_picker, true, "Interactive prompt history picker"},
    {:hook_prompts, true, "Pass prompt/request text into hook execution flows"},
    {:kairos_brief, true, "Brief-only transcript layout, BriefTool-oriented UX"},
    {:kairos_channels, true, "Channel notices and callback plumbing around MCP/channel messaging"},
    {:lodestone, true, "Deep-link / protocol-registration related flows"},
    {:message_actions, true, "Message action entrypoints in the interactive UI"},
    {:new_init, true, "Newer /init decision path"},
    {:quick_search, true, "Prompt quick-search behavior"},
    {:shot_stats, true, "Additional shot-distribution stats views"},
    {:token_budget, true, "Token budget tracking, prompt triggers, and token warning UI"},
    {:ultraplan, true, "/ultraplan command, prompt triggers, and exit-plan affordances"},
    {:ultrathink, true, "Extra thinking-depth mode switch"},
    {:voice_mode, true, "Voice toggling, dictation keybindings, voice notices, and voice UI"},

    # ── Working Experimental: Agent, Memory, and Planning ───────────────────
    {:agent_memory_snapshot, true, "Store extra custom-agent memory snapshot state in the app"},
    {:agent_triggers, true, "Local cron/trigger tools and bundled trigger-related skills"},
    {:agent_triggers_remote, true, "Remote trigger tool path"},
    {:builtin_explore_plan_agents, true, "Built-in explore/plan agent presets"},
    {:cached_microcompact, true, "Cached microcompact state through query and API flows"},
    {:compaction_reminders, true, "Reminder copy around compaction and attachment flows"},
    {:extract_memories, true, "Post-query memory extraction hooks"},
    {:prompt_cache_break_detection, true, "Cache-break detection around compaction/query/API flow"},
    {:teammem, true, "Team-memory files, watcher hooks, and related UI messages"},
    {:verification_agent, true, "Verification-agent guidance in prompts and task/todo tooling"},

    # ── Working Experimental: Tools, Permissions, and Remote ────────────────
    {:bash_classifier, true, "Classifier-assisted bash permission decisions"},
    {:bridge_mode, true, "Remote Control / REPL bridge command and entitlement paths"},
    {:ccr_auto_connect, true, "CCR auto-connect default path"},
    {:ccr_mirror, true, "Outbound-only CCR mirror sessions"},
    {:ccr_remote_setup, true, "Remote setup command path"},
    {:chicago_mcp, true, "Computer-use MCP integration paths and wrapper loading"},
    {:connector_text, true, "Connector-text block handling in API/logging/UI paths"},
    {:mcp_rich_output, true, "Richer MCP UI rendering"},
    {:native_clipboard_image, true, "Native macOS clipboard image fast path"},
    {:powershell_auto_mode, true, "PowerShell-specific auto-mode permission handling"},
    {:tree_sitter_bash, true, "Tree-sitter bash parser backend"},
    {:tree_sitter_bash_shadow, true, "Tree-sitter bash shadow rollout path"},
    {:unattended_retry, true, "Unattended retry behavior in API retry flows"},

    # ── Bundle-Clean Support Flags (plumbing / telemetry) ───────────────────
    {:ablation_baseline, true, "CLI ablation/baseline entrypoint toggle"},
    {:allow_test_versions, true, "Allow test versions in native installer flows"},
    {:anti_distillation_cc, true, "Add anti-distillation request metadata"},
    {:break_cache_command, true, "Inject the break-cache command path"},
    {:coworker_type_telemetry, true, "Add coworker-type telemetry fields"},
    {:download_user_settings, true, "Enable settings-sync pull paths"},
    {:dump_system_prompt, true, "Enable system-prompt dump path"},
    {:file_persistence, true, "Enable file persistence plumbing"},
    {:hard_fail, true, "Enable stricter failure/logging behavior"},
    {:is_libc_glibc, true, "Force glibc environment detection"},
    {:is_libc_musl, true, "Force musl environment detection"},
    {:native_client_attestation, true, "Add native attestation marker text in system header"},
    {:perfetto_tracing, true, "Enable perfetto tracing hooks"},
    {:skill_improvement, true, "Enable skill-improvement hooks"},
    {:skip_detection_when_autoupdates_disabled, true,
     "Skip updater detection when auto-updates are disabled"},
    {:slow_operation_logging, true, "Enable slow-operation logging"},
    {:upload_user_settings, true, "Enable settings-sync push paths"},

    # ── Broken: Easy Reconstruction Path ────────────────────────────────────
    # These bundle cleanly in principle but had missing asset/file blockers.
    # Disabled by default until their backing files are ported.
    {:auto_theme, false, "OSC 11 system theme watcher and auto-theming"},
    {:bg_sessions, false, "Background session CLI fast-path"},
    {:buddy, false, "Buddy UI and prompt-input hooks"},
    {:building_claude_apps, false, "Building-Claude-apps documentation/entrypoint"},
    {:commit_attribution, false, "Attribution hooks for commit operations"},
    {:fork_subagent, false, "/fork command and fork-subagent rendering"},
    {:history_snip, false, "/force-snip command and snipping tools"},
    {:kairos_github_webhooks, false, "SubscribePRTool and GitHub webhook handling"},
    {:kairos_push_notification, false, "Push notification tool integration"},
    {:mcp_skills, false, "MCP skill registry layer"},
    {:memory_shape_telemetry, false, "Memory shape telemetry hooks"},
    {:overflow_test_tool, false, "Overflow test tool (test-only)"},
    {:run_skill_generator, false, "Bundled skill generator entrypoint"},
    {:templates, false, "Template job handlers in CLI fast-path"},
    {:torch, false, "/torch command entrypoint"},
    {:transcript_classifier, false, "Transcript classifier with yolo-classifier prompts"},

    # ── Broken: Medium-Sized Gaps ────────────────────────────────────────────
    {:byoc_environment_runner, false, "BYOC environment runner"},
    {:context_collapse, false, "CtxInspectTool and context collapse"},
    {:coordinator_mode, false, "Coordinator worker agent mode"},
    {:daemon, false, "Daemon worker registry and process management"},
    {:direct_connect, false, "Direct connect URL parsing and server"},
    {:experimental_skill_search, false, "Local skill search service"},
    {:monitor_tool, false, "MonitorTool integration"},
    {:reactive_compact, false, "Reactive compaction service"},
    {:review_artifact, false, "Review artifact hunter"},
    {:self_hosted_runner, false, "Self-hosted runner main entry"},
    {:ssh_remote, false, "SSH session creation and remote tooling"},
    {:terminal_panel, false, "TerminalCaptureTool and terminal panel"},
    {:uds_inbox, false, "Unix domain socket inbox messaging"},
    {:web_browser_tool, false, "WebBrowserTool integration"},
    {:workflow_scripts, false, "Workflow scripts and WorkflowTool"},

    # ── Broken: Large Missing Subsystems ────────────────────────────────────
    {:kairos, false, "Full Kairos assistant stack (missing src/assistant)"},
    {:kairos_dream, false, "Dream-task behavior (missing src/dream)"},
    {:proactive, false, "Proactive task/tool stack (missing src/proactive)"}
  ]

  # Pre-compute the atom list for validation.
  @known_flags @flags |> Enum.map(&elem(&1, 0))

  # Pre-compute the defaults map for ETS initialisation.
  @defaults @flags |> Map.new(fn {flag, default, _desc} -> {flag, default} end)

  # ---------------------------------------------------------------------------
  # Types
  # ---------------------------------------------------------------------------

  @type flag :: atom()

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc """
  Returns true when the given feature flag is enabled.

  Checks in priority order:
  1. Application config: `Application.get_env(:claude_code, :features, [])` keyword
  2. Runtime ETS override (set via `enable/1` or `disable/1`)
  3. Compiled-in default from the flag definition table

  Unknown flags are treated as disabled and a warning is logged once.

  ## Examples

      iex> ClaudeCode.Features.Flags.enabled?(:extract_memories)
      true

      iex> ClaudeCode.Features.Flags.enabled?(:kairos)
      false
  """
  @spec enabled?(flag()) :: boolean()
  def enabled?(flag) when is_atom(flag) do
    case Map.fetch(@defaults, flag) do
      :error ->
        require Logger
        Logger.warning("[Features.Flags] unknown flag: #{inspect(flag)}")
        false

      {:ok, compiled_default} ->
        # 1. Application config wins over ETS and compiled defaults.
        app_env = Application.get_env(:claude_code, :features, [])

        case Keyword.fetch(app_env, flag) do
          {:ok, value} when is_boolean(value) ->
            value

          _ ->
            # 2. ETS runtime override.
            case ets_lookup(flag) do
              {:ok, value} -> value
              :miss -> compiled_default
            end
        end
    end
  end

  @doc """
  Enable a feature flag at runtime.

  Persists in ETS for the lifetime of the current VM; does not survive restarts.
  Application config (`:claude_code, :features`) takes precedence if set.
  """
  @spec enable(flag()) :: :ok
  def enable(flag) when is_atom(flag) do
    ensure_table!()
    :ets.insert(@table, {flag, true})
    :ok
  end

  @doc """
  Disable a feature flag at runtime.

  Persists in ETS for the lifetime of the current VM; does not survive restarts.
  Application config (`:claude_code, :features`) takes precedence if set.
  """
  @spec disable(flag()) :: :ok
  def disable(flag) when is_atom(flag) do
    ensure_table!()
    :ets.insert(@table, {flag, false})
    :ok
  end

  @doc """
  Reset a flag to its compiled-in default, removing any ETS override.
  """
  @spec reset(flag()) :: :ok
  def reset(flag) when is_atom(flag) do
    if table_exists?() do
      :ets.delete(@table, flag)
    end

    :ok
  end

  @doc """
  Returns all flags with their current effective state.

  The map is keyed by atom flag name. Useful for debugging and health checks.
  """
  @spec all() :: %{flag() => boolean()}
  def all do
    Map.new(@known_flags, fn flag -> {flag, enabled?(flag)} end)
  end

  @doc """
  Returns the list of all known flag atoms.
  """
  @spec known_flags() :: [flag()]
  def known_flags, do: @known_flags

  @doc """
  Returns flags grouped by their current state.

      %{enabled: [:extract_memories, ...], disabled: [:kairos, ...]}
  """
  @spec summary() :: %{enabled: [flag()], disabled: [flag()]}
  def summary do
    {enabled, disabled} =
      @known_flags
      |> Enum.split_with(&enabled?/1)

    %{enabled: enabled, disabled: disabled}
  end

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  defp ets_lookup(flag) do
    if table_exists?() do
      case :ets.lookup(@table, flag) do
        [{^flag, value}] -> {:ok, value}
        [] -> :miss
      end
    else
      :miss
    end
  end

  defp table_exists? do
    :ets.whereis(@table) != :undefined
  end

  defp ensure_table! do
    if not table_exists?() do
      :ets.new(@table, [:named_table, :set, :public, read_concurrency: true])
    end
  end
end
