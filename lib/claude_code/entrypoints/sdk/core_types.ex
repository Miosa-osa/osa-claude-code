defmodule ClaudeCode.Entrypoints.SDK.CoreTypes do
  @moduledoc """
  Core serialisable types shared by SDK consumers and SDK builders.

  Ported from: src/entrypoints/sdk/coreTypes.ts and src/entrypoints/sdk/coreSchemas.ts

  These types represent the stable, serialisable surface of the Claude Code SDK:
  messages, configs, model usage, MCP server configs, permission modes, and the
  hook event catalogue.  They carry no runtime callbacks or opaque references
  and can therefore cross process boundaries (e.g. via JSON over stdio).

  ## Organisation

  - **Usage / model** — `t:model_usage/0`, `t:thinking_config/0`
  - **Output format** — `t:output_format/0`
  - **Config** — `t:api_key_source/0`, `t:config_scope/0`
  - **MCP server configs** — `t:mcp_server_config/0` and its variants
  - **Permission** — `t:permission_mode/0`, `t:permission_update/0`
  - **Messages** — `t:sdk_message/0`, `t:sdk_user_message/0`, `t:sdk_result_message/0`
  - **Account / model info** — `t:account_info/0`, `t:model_info/0`
  - **Agent** — `t:agent_definition/0`, `t:agent_info/0`
  - **Hook events** — `t:hook_event/0`, `hook_events/0` constant
  - **Exit reasons** — `t:exit_reason/0`, `exit_reasons/0` constant
  """

  # ── Usage & model ──────────────────────────────────────────────────────────────

  @typedoc "Token / cost usage for a single model call."
  @type model_usage :: %{
          required(:input_tokens) => non_neg_integer(),
          required(:output_tokens) => non_neg_integer(),
          required(:cache_read_input_tokens) => non_neg_integer(),
          required(:cache_creation_input_tokens) => non_neg_integer(),
          required(:web_search_requests) => non_neg_integer(),
          required(:cost_usd) => float(),
          required(:context_window) => non_neg_integer(),
          required(:max_output_tokens) => non_neg_integer()
        }

  @typedoc "Claude decides when and how much to think (Opus 4.6+)."
  @type thinking_adaptive :: %{required(:type) => :adaptive}

  @typedoc "Fixed thinking token budget (older models)."
  @type thinking_enabled :: %{
          required(:type) => :enabled,
          optional(:budget_tokens) => non_neg_integer()
        }

  @typedoc "No extended thinking."
  @type thinking_disabled :: %{required(:type) => :disabled}

  @typedoc """
  Controls Claude's thinking / reasoning behaviour.

  When set, takes precedence over the deprecated `max_thinking_tokens` field.
  """
  @type thinking_config :: thinking_adaptive() | thinking_enabled() | thinking_disabled()

  # ── Output format ──────────────────────────────────────────────────────────────

  @typedoc "Request the model to respond in a JSON schema-constrained format."
  @type output_format :: %{
          required(:type) => :json_schema,
          required(:schema) => %{String.t() => term()}
        }

  # ── Config ─────────────────────────────────────────────────────────────────────

  @typedoc "Source of the Anthropic API key."
  @type api_key_source :: :user | :project | :org | :temporary | :oauth

  @typedoc "Config scope for settings operations."
  @type config_scope :: :local | :user | :project

  # ── MCP server configs ─────────────────────────────────────────────────────────

  @typedoc "Stdio-transport MCP server configuration."
  @type mcp_stdio_server_config :: %{
          required(:command) => String.t(),
          optional(:type) => :stdio,
          optional(:args) => [String.t()],
          optional(:env) => %{String.t() => String.t()}
        }

  @typedoc "SSE-transport MCP server configuration."
  @type mcp_sse_server_config :: %{
          required(:type) => :sse,
          required(:url) => String.t(),
          optional(:headers) => %{String.t() => String.t()}
        }

  @typedoc "HTTP-transport MCP server configuration."
  @type mcp_http_server_config :: %{
          required(:type) => :http,
          required(:url) => String.t(),
          optional(:headers) => %{String.t() => String.t()}
        }

  @typedoc "In-process SDK MCP server configuration."
  @type mcp_sdk_server_config :: %{
          required(:type) => :sdk,
          required(:name) => String.t()
        }

  @typedoc "Claude-AI proxy server configuration (output-only, not for process transport)."
  @type mcp_claude_ai_proxy_server_config :: %{
          required(:type) => :claudeai_proxy,
          required(:url) => String.t(),
          required(:id) => String.t()
        }

  @typedoc "Any MCP server configuration accepted by the process transport layer."
  @type mcp_server_config ::
          mcp_stdio_server_config()
          | mcp_sse_server_config()
          | mcp_http_server_config()
          | mcp_sdk_server_config()

  @typedoc "MCP server config including output-only types (e.g. status responses)."
  @type mcp_server_status_config :: mcp_server_config() | mcp_claude_ai_proxy_server_config()

  @typedoc """
  Status information for an MCP server connection.

  Returned by `getServerStatus` and similar SDK queries.
  """
  @type mcp_server_status :: %{
          required(:name) => String.t(),
          required(:status) => :connected | :failed | :needs_auth | :pending | :disabled,
          optional(:server_info) => %{
            required(:name) => String.t(),
            required(:version) => String.t()
          },
          optional(:error) => String.t(),
          optional(:config) => mcp_server_status_config(),
          optional(:scope) => String.t(),
          optional(:tools) => [
            %{
              required(:name) => String.t(),
              optional(:description) => String.t(),
              optional(:annotations) => %{
                optional(:read_only) => boolean(),
                optional(:destructive) => boolean(),
                optional(:open_world) => boolean()
              }
            }
          ],
          optional(:capabilities) => %{optional(:experimental) => map()}
        }

  @typedoc "Result of a `setMcpServers` operation."
  @type mcp_set_servers_result :: %{
          required(:added) => [String.t()],
          required(:removed) => [String.t()],
          required(:errors) => %{String.t() => String.t()}
        }

  # ── Permission ─────────────────────────────────────────────────────────────────

  @typedoc "Permission mode controlling how tool-use is gated."
  @type permission_mode ::
          :default
          | :auto
          | :plan
          | :accept_edits
          | :bypass_permissions

  @typedoc "A permission update directive sent from the SDK."
  @type permission_update :: %{
          optional(:allow) => [String.t()],
          optional(:deny) => [String.t()]
        }

  # ── Messages ───────────────────────────────────────────────────────────────────

  @typedoc "A message in the SDK conversation stream."
  @type sdk_message :: map()

  @typedoc "A user-turn message submitted via the SDK."
  @type sdk_user_message :: %{
          required(:type) => :user,
          required(:message) => String.t() | [map()]
        }

  @typedoc "The final result message produced at the end of a turn."
  @type sdk_result_message :: %{
          required(:type) => :result,
          required(:subtype) => :success | :error,
          optional(:cost_usd) => float(),
          optional(:usage) => model_usage(),
          optional(:result) => String.t()
        }

  # ── Account / model info ───────────────────────────────────────────────────────

  @typedoc "Account information returned during SDK session initialisation."
  @type account_info :: %{
          optional(:email) => String.t(),
          optional(:name) => String.t(),
          optional(:login_provider) => String.t()
        }

  @typedoc "Information about a model available to the current session."
  @type model_info :: %{
          required(:id) => String.t(),
          required(:display_name) => String.t(),
          optional(:is_default) => boolean()
        }

  @typedoc "Fast-mode (extended thinking) state for the current session."
  @type fast_mode_state :: :on | :off | :unavailable

  # ── Slash commands ─────────────────────────────────────────────────────────────

  @typedoc "A slash command available to the user."
  @type slash_command :: %{
          required(:name) => String.t(),
          required(:description) => String.t(),
          optional(:argument_hint) => String.t()
        }

  # ── Agent types ────────────────────────────────────────────────────────────────

  @typedoc "Definition of a custom agent provided via the SDK."
  @type agent_definition :: %{
          optional(:system_prompt) => String.t(),
          optional(:model) => String.t(),
          optional(:allowed_tools) => [String.t()]
        }

  @typedoc "Information about a registered agent."
  @type agent_info :: %{
          required(:name) => String.t(),
          optional(:description) => String.t()
        }

  # ── Hook events ────────────────────────────────────────────────────────────────

  @typedoc "Name of a lifecycle hook event."
  @type hook_event ::
          :pre_tool_use
          | :post_tool_use
          | :post_tool_use_failure
          | :notification
          | :user_prompt_submit
          | :session_start
          | :session_end
          | :stop
          | :stop_failure
          | :subagent_start
          | :subagent_stop
          | :pre_compact
          | :post_compact
          | :permission_request
          | :permission_denied
          | :setup
          | :teammate_idle
          | :task_created
          | :task_completed
          | :elicitation
          | :elicitation_result
          | :config_change
          | :worktree_create
          | :worktree_remove
          | :instructions_loaded
          | :cwd_changed
          | :file_changed

  @doc """
  All hook event names as atoms. Mirrors the `HOOK_EVENTS` const array in TS.
  """
  @spec hook_events() :: [hook_event()]
  def hook_events do
    [
      :pre_tool_use,
      :post_tool_use,
      :post_tool_use_failure,
      :notification,
      :user_prompt_submit,
      :session_start,
      :session_end,
      :stop,
      :stop_failure,
      :subagent_start,
      :subagent_stop,
      :pre_compact,
      :post_compact,
      :permission_request,
      :permission_denied,
      :setup,
      :teammate_idle,
      :task_created,
      :task_completed,
      :elicitation,
      :elicitation_result,
      :config_change,
      :worktree_create,
      :worktree_remove,
      :instructions_loaded,
      :cwd_changed,
      :file_changed
    ]
  end

  @doc """
  All hook event names as strings (wire format).
  """
  @spec hook_events_string() :: [String.t()]
  def hook_events_string do
    [
      "PreToolUse",
      "PostToolUse",
      "PostToolUseFailure",
      "Notification",
      "UserPromptSubmit",
      "SessionStart",
      "SessionEnd",
      "Stop",
      "StopFailure",
      "SubagentStart",
      "SubagentStop",
      "PreCompact",
      "PostCompact",
      "PermissionRequest",
      "PermissionDenied",
      "Setup",
      "TeammateIdle",
      "TaskCreated",
      "TaskCompleted",
      "Elicitation",
      "ElicitationResult",
      "ConfigChange",
      "WorktreeCreate",
      "WorktreeRemove",
      "InstructionsLoaded",
      "CwdChanged",
      "FileChanged"
    ]
  end

  # ── Exit reasons ───────────────────────────────────────────────────────────────

  @typedoc "Reason a session ended."
  @type exit_reason ::
          :clear
          | :resume
          | :logout
          | :prompt_input_exit
          | :other
          | :bypass_permissions_disabled

  @doc """
  All exit reason atoms. Mirrors the `EXIT_REASONS` const array in TS.
  """
  @spec exit_reasons() :: [exit_reason()]
  def exit_reasons do
    [:clear, :resume, :logout, :prompt_input_exit, :other, :bypass_permissions_disabled]
  end

  # ── Helpers ────────────────────────────────────────────────────────────────────

  @doc """
  Convert a string hook event name (e.g. `"PreToolUse"`) to its atom form
  (`:pre_tool_use`), or return `{:error, :unknown}`.
  """
  @spec hook_event_from_string(String.t()) :: {:ok, hook_event()} | {:error, :unknown}
  def hook_event_from_string(name) when is_binary(name) do
    atom_name =
      name
      |> Macro.underscore()
      |> String.to_atom()

    if atom_name in hook_events(),
      do: {:ok, atom_name},
      else: {:error, :unknown}
  end

  @doc """
  Convert a hook event atom to its string wire-format name.
  """
  @spec hook_event_to_string(hook_event()) :: String.t()
  def hook_event_to_string(atom) when is_atom(atom) do
    atom
    |> Atom.to_string()
    |> Macro.camelize()
  end
end
