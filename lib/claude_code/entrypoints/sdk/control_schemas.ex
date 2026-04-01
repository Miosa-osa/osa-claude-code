defmodule ClaudeCode.Entrypoints.SDK.ControlSchemas do
  @moduledoc """
  SDK control protocol schemas — the message contract between SDK
  implementations and the Claude Code CLI process.

  Ported from: src/entrypoints/sdk/controlSchemas.ts and
               src/entrypoints/sdk/controlTypes.ts

  ## Overview

  SDK builders (e.g. the Python SDK, CI harnesses) communicate with the CLI
  via a bidirectional control protocol layered on top of the normal
  user-message / assistant-message stream.  Control messages carry a
  `subtype` discriminant and are typed here so that both sides of the wire
  can validate them before acting.

  ### Request flow

  ```
  SDK → CLI : SDKControlRequest  (initialise, interrupt, permission, …)
  CLI → SDK : SDKControlResponse (initialise response, hook callback, …)
  ```

  ### Message subtypes

  | Subtype               | Direction | Purpose                                     |
  |-----------------------|-----------|---------------------------------------------|
  | `initialize`          | →         | Start a session with hooks / MCP config     |
  | `interrupt`           | →         | Abort the current turn                      |
  | `can_use_tool`        | ←         | Request permission for a tool call          |
  | `set_permission_mode` | →         | Change permission mode                      |
  | `set_model`           | →         | Override the active model                   |
  | `set_mcp_servers`     | →         | Add / remove MCP servers                    |
  | `get_mcp_servers`     | →         | Query connected MCP servers                 |
  | `hook_callback`       | →         | Respond to a hook event                     |
  | `update_config`       | →         | Write a config value                        |
  | `elicitation_response`| →         | Respond to an elicitation request           |

  ## Usage

      alias ClaudeCode.Entrypoints.SDK.ControlSchemas

      {:ok, msg} = ControlSchemas.parse_request(%{"subtype" => "interrupt"})
  """

  alias ClaudeCode.Entrypoints.SDK.CoreTypes

  # ── Hook callback matcher ──────────────────────────────────────────────────────

  @typedoc """
  Configuration for matching and routing hook callbacks.

  - `matcher` — optional glob/regex pattern; when omitted the callback handles
    any event of the registered type.
  - `hook_callback_ids` — IDs the SDK registered for this match.
  - `timeout` — optional per-callback timeout in milliseconds.
  """
  @type hook_callback_matcher :: %{
          required(:hook_callback_ids) => [String.t()],
          optional(:matcher) => String.t(),
          optional(:timeout) => non_neg_integer()
        }

  # ── Control request types ──────────────────────────────────────────────────────

  @typedoc "Initialise a new SDK session."
  @type sdk_control_initialize_request :: %{
          required(:subtype) => :initialize,
          optional(:hooks) => %{CoreTypes.hook_event() => [hook_callback_matcher()]},
          optional(:sdk_mcp_servers) => [String.t()],
          optional(:json_schema) => %{String.t() => term()},
          optional(:system_prompt) => String.t(),
          optional(:append_system_prompt) => String.t(),
          optional(:agents) => %{String.t() => CoreTypes.agent_definition()},
          optional(:prompt_suggestions) => boolean(),
          optional(:agent_progress_summaries) => boolean()
        }

  @typedoc "Interrupt (cancel) the currently running conversation turn."
  @type sdk_control_interrupt_request :: %{required(:subtype) => :interrupt}

  @typedoc "Request permission to use a specific tool with the given input."
  @type sdk_control_permission_request :: %{
          required(:subtype) => :can_use_tool,
          required(:tool_name) => String.t(),
          required(:input) => %{String.t() => term()},
          required(:tool_use_id) => String.t(),
          optional(:permission_suggestions) => [CoreTypes.permission_update()],
          optional(:blocked_path) => String.t(),
          optional(:decision_reason) => String.t(),
          optional(:title) => String.t(),
          optional(:display_name) => String.t(),
          optional(:agent_id) => String.t(),
          optional(:description) => String.t()
        }

  @typedoc "Set the permission mode for subsequent tool-use decisions."
  @type sdk_control_set_permission_mode_request :: %{
          required(:subtype) => :set_permission_mode,
          required(:mode) => CoreTypes.permission_mode(),
          optional(:ultraplan) => boolean()
        }

  @typedoc "Override the active model for this session."
  @type sdk_control_set_model_request :: %{
          required(:subtype) => :set_model,
          required(:model) => String.t()
        }

  @typedoc "Add or remove MCP servers from the active session."
  @type sdk_control_set_mcp_servers_request :: %{
          required(:subtype) => :set_mcp_servers,
          required(:servers) => %{String.t() => CoreTypes.mcp_server_config()}
        }

  @typedoc "Query the status of all connected MCP servers."
  @type sdk_control_get_mcp_servers_request :: %{required(:subtype) => :get_mcp_servers}

  @typedoc "Respond to a hook event callback from the CLI."
  @type sdk_control_hook_callback_request :: %{
          required(:subtype) => :hook_callback,
          required(:hook_callback_id) => String.t(),
          optional(:response) => map()
        }

  @typedoc "Write a configuration value for the current scope."
  @type sdk_control_update_config_request :: %{
          required(:subtype) => :update_config,
          required(:key) => String.t(),
          required(:value) => term(),
          optional(:scope) => CoreTypes.config_scope()
        }

  @typedoc "Respond to an elicitation (model-generated form) request."
  @type sdk_control_elicitation_response :: %{
          required(:subtype) => :elicitation_response,
          required(:elicitation_id) => String.t(),
          optional(:response) => map()
        }

  @typedoc "Union of all SDK control request types."
  @type sdk_control_request ::
          sdk_control_initialize_request()
          | sdk_control_interrupt_request()
          | sdk_control_permission_request()
          | sdk_control_set_permission_mode_request()
          | sdk_control_set_model_request()
          | sdk_control_set_mcp_servers_request()
          | sdk_control_get_mcp_servers_request()
          | sdk_control_hook_callback_request()
          | sdk_control_update_config_request()
          | sdk_control_elicitation_response()

  # ── Control response types ─────────────────────────────────────────────────────

  @typedoc "Response to an `initialize` control request."
  @type sdk_control_initialize_response :: %{
          required(:commands) => [CoreTypes.slash_command()],
          required(:agents) => [CoreTypes.agent_info()],
          required(:output_style) => String.t(),
          required(:available_output_styles) => [String.t()],
          required(:models) => [CoreTypes.model_info()],
          required(:account) => CoreTypes.account_info(),
          optional(:pid) => non_neg_integer(),
          optional(:fast_mode_state) => CoreTypes.fast_mode_state()
        }

  @typedoc "Response sent when the CLI requests a permission decision."
  @type sdk_control_permission_response :: %{
          required(:tool_use_id) => String.t(),
          required(:decision) => :allow | :deny,
          optional(:updated_input) => %{String.t() => term()}
        }

  @typedoc "Union of all SDK control response types."
  @type sdk_control_response ::
          sdk_control_initialize_response()
          | sdk_control_permission_response()
          | map()

  # ── Parsing helpers ────────────────────────────────────────────────────────────

  @doc """
  Parse an incoming control-request JSON-decoded map.

  Returns `{:ok, sdk_control_request()}` or `{:error, reason}`.

  The map may use string keys (as produced by JSON decoding) or atom keys.
  The `subtype` field is normalised to an atom.
  """
  @spec parse_request(map()) :: {:ok, sdk_control_request()} | {:error, String.t()}
  def parse_request(raw) when is_map(raw) do
    subtype_raw = Map.get(raw, "subtype") || Map.get(raw, :subtype)

    case normalise_subtype(subtype_raw) do
      {:ok, subtype} ->
        {:ok, normalise_request(subtype, raw)}

      :error ->
        {:error, "unknown or missing subtype: #{inspect(subtype_raw)}"}
    end
  end

  def parse_request(other), do: {:error, "expected a map, got #{inspect(other)}"}

  @doc """
  Build a control response map for the `initialize` subtype.
  """
  @spec build_initialize_response(
          [CoreTypes.slash_command()],
          [CoreTypes.agent_info()],
          String.t(),
          [String.t()],
          [CoreTypes.model_info()],
          CoreTypes.account_info(),
          keyword()
        ) :: sdk_control_initialize_response()
  def build_initialize_response(commands, agents, output_style, available_styles, models, account, opts \\ []) do
    base = %{
      commands: commands,
      agents: agents,
      output_style: output_style,
      available_output_styles: available_styles,
      models: models,
      account: account
    }

    base
    |> maybe_put(:pid, Keyword.get(opts, :pid))
    |> maybe_put(:fast_mode_state, Keyword.get(opts, :fast_mode_state))
  end

  # ── Private helpers ────────────────────────────────────────────────────────────

  @valid_subtypes ~w[
    initialize interrupt can_use_tool set_permission_mode set_model
    set_mcp_servers get_mcp_servers hook_callback update_config
    elicitation_response
  ]a

  defp normalise_subtype(s) when is_binary(s) do
    atom = s |> Macro.underscore() |> String.to_atom()

    if atom in @valid_subtypes, do: {:ok, atom}, else: :error
  end

  defp normalise_subtype(s) when is_atom(s) and s in @valid_subtypes, do: {:ok, s}
  defp normalise_subtype(_), do: :error

  defp normalise_request(:initialize, raw) do
    %{
      subtype: :initialize,
      hooks: get_field(raw, "hooks"),
      sdk_mcp_servers: get_field(raw, "sdkMcpServers") || get_field(raw, "sdk_mcp_servers"),
      json_schema: get_field(raw, "jsonSchema") || get_field(raw, "json_schema"),
      system_prompt: get_field(raw, "systemPrompt") || get_field(raw, "system_prompt"),
      append_system_prompt:
        get_field(raw, "appendSystemPrompt") || get_field(raw, "append_system_prompt"),
      agents: get_field(raw, "agents"),
      prompt_suggestions:
        get_field(raw, "promptSuggestions") || get_field(raw, "prompt_suggestions"),
      agent_progress_summaries:
        get_field(raw, "agentProgressSummaries") || get_field(raw, "agent_progress_summaries")
    }
    |> drop_nils()
  end

  defp normalise_request(:interrupt, _raw), do: %{subtype: :interrupt}

  defp normalise_request(:can_use_tool, raw) do
    %{
      subtype: :can_use_tool,
      tool_name: get_field(raw, "tool_name") || get_field(raw, "toolName"),
      input: get_field(raw, "input") || %{},
      permission_suggestions:
        get_field(raw, "permissionSuggestions") || get_field(raw, "permission_suggestions"),
      blocked_path: get_field(raw, "blockedPath") || get_field(raw, "blocked_path"),
      decision_reason: get_field(raw, "decisionReason") || get_field(raw, "decision_reason"),
      title: get_field(raw, "title"),
      display_name: get_field(raw, "displayName") || get_field(raw, "display_name"),
      tool_use_id: get_field(raw, "toolUseId") || get_field(raw, "tool_use_id"),
      agent_id: get_field(raw, "agentId") || get_field(raw, "agent_id"),
      description: get_field(raw, "description")
    }
    |> drop_nils()
  end

  defp normalise_request(:set_permission_mode, raw) do
    mode_raw = get_field(raw, "mode")
    mode = if is_binary(mode_raw), do: String.to_atom(mode_raw), else: mode_raw

    %{subtype: :set_permission_mode, mode: mode}
    |> maybe_put(:ultraplan, get_field(raw, "ultraplan"))
  end

  defp normalise_request(:set_model, raw) do
    %{subtype: :set_model, model: get_field(raw, "model")}
  end

  defp normalise_request(:set_mcp_servers, raw) do
    %{subtype: :set_mcp_servers, servers: get_field(raw, "servers") || %{}}
  end

  defp normalise_request(:get_mcp_servers, _raw), do: %{subtype: :get_mcp_servers}

  defp normalise_request(:hook_callback, raw) do
    %{
      subtype: :hook_callback,
      hook_callback_id:
        get_field(raw, "hookCallbackId") || get_field(raw, "hook_callback_id")
    }
    |> maybe_put(:response, get_field(raw, "response"))
  end

  defp normalise_request(:update_config, raw) do
    scope_raw = get_field(raw, "scope")
    scope = if is_binary(scope_raw), do: String.to_atom(scope_raw), else: scope_raw

    %{subtype: :update_config, key: get_field(raw, "key"), value: get_field(raw, "value")}
    |> maybe_put(:scope, scope)
  end

  defp normalise_request(:elicitation_response, raw) do
    %{
      subtype: :elicitation_response,
      elicitation_id: get_field(raw, "elicitationId") || get_field(raw, "elicitation_id")
    }
    |> maybe_put(:response, get_field(raw, "response"))
  end

  defp normalise_request(_subtype, raw), do: raw

  defp get_field(map, key) when is_binary(key) do
    Map.get(map, key) || Map.get(map, String.to_atom(key))
  end

  defp drop_nils(map) do
    Map.reject(map, fn {_k, v} -> is_nil(v) end)
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)
end
