defmodule ClaudeCode.State.AppState do
  @moduledoc """
  AppState struct definition.

  Ported from: src/state/AppStateStore.ts

  Represents the full session state for a Claude Code session. All fields have
  safe defaults. This struct is held and broadcast by `ClaudeCode.State.Store`.

  ## Permission Modes

    - `:default`             — prompt user for sensitive actions (standard mode)
    - `:plan`                — read-only planning; no filesystem writes or shell
    - `:accept_edits`        — auto-accept file edits, still prompt for Bash
    - `:bypass_permissions`  — skip all permission checks (YOLO / headless)
    - `:dont_ask`            — deny all permission prompts silently

  ## MCP State

  The `:mcp` map holds runtime data populated by `ClaudeCode.MCP` once servers
  connect. It is not persisted across restarts.
  """

  alias ClaudeCode.Types

  @type permission_mode ::
          :default
          | :plan
          | :accept_edits
          | :bypass_permissions
          | :dont_ask

  @type remote_connection_status ::
          :connecting
          | :connected
          | :reconnecting
          | :disconnected

  @type tool_permission_context :: %{
          mode: permission_mode(),
          # alwaysAllow/alwaysDeny/alwaysAsk rule strings per source
          always_allow_rules: %{String.t() => [String.t()]},
          always_deny_rules: %{String.t() => [String.t()]},
          always_ask_rules: %{String.t() => [String.t()]},
          is_bypass_permissions_mode_available: boolean()
        }

  @type mcp_state :: %{
          clients: [map()],
          tools: [map()],
          commands: [map()],
          resources: %{String.t() => [map()]},
          plugin_reconnect_key: non_neg_integer()
        }

  @type plugin_installation_item :: %{
          id: String.t(),
          name: String.t(),
          status: :pending | :installing | :installed | :failed,
          error: String.t() | nil
        }

  @type plugins_state :: %{
          enabled: [map()],
          disabled: [map()],
          commands: [map()],
          errors: [map()],
          installation_status: %{
            marketplaces: [map()],
            plugins: [plugin_installation_item()]
          },
          needs_refresh: boolean()
        }

  @type inbox_message :: %{
          id: String.t(),
          from: String.t(),
          text: String.t(),
          timestamp: String.t(),
          status: :pending | :processing | :processed,
          color: String.t() | nil,
          summary: String.t() | nil
        }

  @type prompt_suggestion :: %{
          text: String.t() | nil,
          prompt_id: :user_intent | :stated_intent | nil,
          shown_at: non_neg_integer(),
          accepted_at: non_neg_integer(),
          generation_request_id: String.t() | nil
        }

  @type t :: %__MODULE__{
          # ── Core session ────────────────────────────────────────────────
          session_id: String.t() | nil,
          verbose: boolean(),
          main_loop_model: String.t() | nil,
          main_loop_model_for_session: String.t() | nil,

          # ── Messages ────────────────────────────────────────────────────
          messages: [Types.message()],

          # ── Working directory ────────────────────────────────────────────
          working_directory: String.t(),

          # ── Permission context ────────────────────────────────────────────
          tool_permission_context: tool_permission_context(),

          # ── MCP ──────────────────────────────────────────────────────────
          mcp: mcp_state(),

          # ── Plugins ──────────────────────────────────────────────────────
          plugins: plugins_state(),

          # ── Cost tracking ────────────────────────────────────────────────
          cost_usd: float(),

          # ── UI state (kept for parity; unused in headless/CLI mode) ──────
          status_line_text: String.t() | nil,
          expanded_view: :none | :tasks | :teammates,
          is_brief_only: boolean(),
          selected_ip_agent_index: integer(),
          coordinator_task_index: integer(),
          view_selection_mode: :none | :selecting_agent | :viewing_agent,
          footer_selection: atom() | nil,
          spinner_tip: String.t() | nil,
          agent: String.t() | nil,

          # ── Remote / bridge ──────────────────────────────────────────────
          remote_session_url: String.t() | nil,
          remote_connection_status: remote_connection_status(),
          remote_background_task_count: non_neg_integer(),
          repl_bridge_enabled: boolean(),
          repl_bridge_explicit: boolean(),
          repl_bridge_outbound_only: boolean(),
          repl_bridge_connected: boolean(),
          repl_bridge_session_active: boolean(),
          repl_bridge_reconnecting: boolean(),
          repl_bridge_connect_url: String.t() | nil,
          repl_bridge_session_url: String.t() | nil,
          repl_bridge_environment_id: String.t() | nil,
          repl_bridge_session_id: String.t() | nil,
          repl_bridge_error: String.t() | nil,
          repl_bridge_initial_name: String.t() | nil,
          show_remote_callout: boolean(),

          # ── Tasks ─────────────────────────────────────────────────────────
          tasks: %{String.t() => map()},
          foregrounded_task_id: String.t() | nil,
          viewing_agent_task_id: String.t() | nil,

          # ── Agent registry ────────────────────────────────────────────────
          # name → agent_id map for routing by name
          agent_name_registry: %{String.t() => String.t()},

          # ── Notifications ─────────────────────────────────────────────────
          notifications: %{current: map() | nil, queue: [map()]},

          # ── Elicitation ───────────────────────────────────────────────────
          elicitation: %{queue: [map()]},

          # ── Prompt suggestion ─────────────────────────────────────────────
          prompt_suggestion: prompt_suggestion(),

          # ── Thinking / prompt suggestion feature flags ────────────────────
          thinking_enabled: boolean() | nil,
          prompt_suggestion_enabled: boolean(),

          # ── Inbox (inter-agent messages) ──────────────────────────────────
          inbox: %{messages: [inbox_message()]},

          # ── Denial tracking (classifier modes) ───────────────────────────
          denial_tracking: map() | nil,

          # ── Auth ──────────────────────────────────────────────────────────
          auth_version: non_neg_integer(),

          # ── Plan mode ─────────────────────────────────────────────────────
          initial_message: map() | nil,
          pending_plan_verification: map() | nil,

          # ── Feature flags ─────────────────────────────────────────────────
          kairos_enabled: boolean(),
          fast_mode: boolean(),
          effort_value: atom() | nil,
          advisor_model: String.t() | nil,
          thinking_budget: non_neg_integer() | nil
        }

  defstruct [
    # ── Core session ──────────────────────────────────────────────────────
    session_id: nil,
    verbose: false,
    main_loop_model: nil,
    main_loop_model_for_session: nil,

    # ── Messages ──────────────────────────────────────────────────────────
    messages: [],

    # ── Working directory ──────────────────────────────────────────────────
    working_directory: File.cwd!(),

    # ── Permission context ─────────────────────────────────────────────────
    tool_permission_context: %{
      mode: :default,
      always_allow_rules: %{},
      always_deny_rules: %{},
      always_ask_rules: %{},
      is_bypass_permissions_mode_available: false
    },

    # ── MCP ───────────────────────────────────────────────────────────────
    mcp: %{
      clients: [],
      tools: [],
      commands: [],
      resources: %{},
      plugin_reconnect_key: 0
    },

    # ── Plugins ───────────────────────────────────────────────────────────
    plugins: %{
      enabled: [],
      disabled: [],
      commands: [],
      errors: [],
      installation_status: %{
        marketplaces: [],
        plugins: []
      },
      needs_refresh: false
    },

    # ── Cost tracking ──────────────────────────────────────────────────────
    cost_usd: 0.0,

    # ── UI state ──────────────────────────────────────────────────────────
    status_line_text: nil,
    expanded_view: :none,
    is_brief_only: false,
    selected_ip_agent_index: -1,
    coordinator_task_index: -1,
    view_selection_mode: :none,
    footer_selection: nil,
    spinner_tip: nil,
    agent: nil,

    # ── Remote / bridge ───────────────────────────────────────────────────
    remote_session_url: nil,
    remote_connection_status: :connecting,
    remote_background_task_count: 0,
    repl_bridge_enabled: false,
    repl_bridge_explicit: false,
    repl_bridge_outbound_only: false,
    repl_bridge_connected: false,
    repl_bridge_session_active: false,
    repl_bridge_reconnecting: false,
    repl_bridge_connect_url: nil,
    repl_bridge_session_url: nil,
    repl_bridge_environment_id: nil,
    repl_bridge_session_id: nil,
    repl_bridge_error: nil,
    repl_bridge_initial_name: nil,
    show_remote_callout: false,

    # ── Tasks ─────────────────────────────────────────────────────────────
    tasks: %{},
    foregrounded_task_id: nil,
    viewing_agent_task_id: nil,

    # ── Agent registry ────────────────────────────────────────────────────
    agent_name_registry: %{},

    # ── Notifications ─────────────────────────────────────────────────────
    notifications: %{current: nil, queue: []},

    # ── Elicitation ───────────────────────────────────────────────────────
    elicitation: %{queue: []},

    # ── Prompt suggestion ─────────────────────────────────────────────────
    prompt_suggestion: %{
      text: nil,
      prompt_id: nil,
      shown_at: 0,
      accepted_at: 0,
      generation_request_id: nil
    },

    # ── Thinking / feature flags ──────────────────────────────────────────
    thinking_enabled: nil,
    prompt_suggestion_enabled: true,

    # ── Inbox ─────────────────────────────────────────────────────────────
    inbox: %{messages: []},

    # ── Denial tracking ───────────────────────────────────────────────────
    denial_tracking: nil,

    # ── Auth ──────────────────────────────────────────────────────────────
    auth_version: 0,

    # ── Plan mode ─────────────────────────────────────────────────────────
    initial_message: nil,
    pending_plan_verification: nil,

    # ── Feature flags ─────────────────────────────────────────────────────
    kairos_enabled: false,
    fast_mode: false,
    effort_value: nil,
    advisor_model: nil,
    thinking_budget: nil
  ]

  @doc """
  Returns a new AppState with all defaults applied.

  Mirrors `getDefaultAppState()` from AppStateStore.ts.
  """
  @spec new() :: t()
  def new, do: %__MODULE__{}

  @doc """
  Returns a new AppState with the given permission mode set.
  """
  @spec new(permission_mode()) :: t()
  def new(mode) when mode in [:default, :plan, :accept_edits, :bypass_permissions, :dont_ask] do
    %__MODULE__{
      tool_permission_context: %{
        mode: mode,
        always_allow_rules: %{},
        always_deny_rules: %{},
        always_ask_rules: %{},
        is_bypass_permissions_mode_available: false
      }
    }
  end

  @doc """
  Returns the current permission mode from state.
  """
  @spec permission_mode(t()) :: permission_mode()
  def permission_mode(%__MODULE__{tool_permission_context: %{mode: mode}}), do: mode

  @doc """
  Returns true when the session is in plan (read-only) mode.
  """
  @spec plan_mode?(t()) :: boolean()
  def plan_mode?(%__MODULE__{tool_permission_context: %{mode: :plan}}), do: true
  def plan_mode?(%__MODULE__{}), do: false

  @doc """
  Returns true when all tool permissions are bypassed (headless / YOLO mode).
  """
  @spec bypass_permissions?(t()) :: boolean()
  def bypass_permissions?(%__MODULE__{tool_permission_context: %{mode: :bypass_permissions}}),
    do: true

  def bypass_permissions?(%__MODULE__{}), do: false

  @doc """
  Updates the permission mode on the tool_permission_context.
  """
  @spec set_permission_mode(t(), permission_mode()) :: t()
  def set_permission_mode(%__MODULE__{} = state, mode)
      when mode in [:default, :plan, :accept_edits, :bypass_permissions, :dont_ask] do
    %{state | tool_permission_context: Map.put(state.tool_permission_context, :mode, mode)}
  end

  @doc """
  Appends a message to the session message history.
  """
  @spec append_message(t(), map()) :: t()
  def append_message(%__MODULE__{messages: msgs} = state, message) do
    %{state | messages: msgs ++ [message]}
  end

  @doc """
  Replaces all messages (e.g. after compaction).
  """
  @spec set_messages(t(), [map()]) :: t()
  def set_messages(%__MODULE__{} = state, messages) when is_list(messages) do
    %{state | messages: messages}
  end

  @doc """
  Updates the cost field by adding `delta_usd` to the running total.
  """
  @spec add_cost(t(), float()) :: t()
  def add_cost(%__MODULE__{cost_usd: current} = state, delta) when is_float(delta) do
    %{state | cost_usd: current + delta}
  end
end
