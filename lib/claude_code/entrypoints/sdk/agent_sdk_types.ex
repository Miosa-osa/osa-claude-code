defmodule ClaudeCode.Entrypoints.SDK.AgentSdkTypes do
  @moduledoc """
  Agent SDK runtime types — callbacks, session interfaces, and tool definitions.

  Ported from: src/entrypoints/agentSdkTypes.ts and
               src/entrypoints/sdk/runtimeTypes.ts (public surface)

  This module exposes the *runtime* side of the SDK API: types that carry
  callbacks, Elixir processes, or opaque references and therefore cannot be
  directly serialised.  For the serialisable, wire-format types see
  `ClaudeCode.Entrypoints.SDK.CoreTypes`.

  ## Public API surface

  - **Query API** — `t:query/0`, `t:options/0` for one-shot prompt requests.
  - **Session API (v2, unstable)** — `t:sdk_session/0`, `t:sdk_session_options/0`
    for multi-turn persistent sessions.
  - **Tool definitions** — `t:sdk_mcp_tool_definition/0` for defining custom
    in-process tools.
  - **MCP server with instance** — `t:mcp_sdk_server_config_with_instance/0`
    wraps a server config plus its live process reference.
  - **Session state** — `t:sdk_session_info/0`, `t:session_message/0` for
    inspecting running sessions.
  - **Lifecycle options** — `t:list_sessions_options/0`,
    `t:get_session_info_options/0`, `t:fork_session_options/0`, etc.
  """

  alias ClaudeCode.Entrypoints.SDK.CoreTypes

  # ── Tool definition ────────────────────────────────────────────────────────────

  @typedoc """
  A custom MCP tool definition for use with `createSdkMcpServer`.

  - `name` — unique tool name.
  - `description` — human-readable description shown to the model.
  - `input_schema` — JSON-schema-compatible map describing the tool's parameters.
  - `handler` — async function called when the tool is invoked.
  - `annotations` — optional read-only / destructive / open-world hints.
  - `search_hint` — optional hint for tool-selection ranking.
  - `always_load` — when `true`, the tool is always included in the context
    window regardless of relevance scoring.
  """
  @type sdk_mcp_tool_definition :: %{
          required(:name) => String.t(),
          required(:description) => String.t(),
          required(:input_schema) => map(),
          required(:handler) => (map(), map() -> {:ok, term()} | {:error, String.t()}),
          optional(:annotations) => %{
            optional(:read_only) => boolean(),
            optional(:destructive) => boolean(),
            optional(:open_world) => boolean()
          },
          optional(:search_hint) => String.t(),
          optional(:always_load) => boolean()
        }

  # ── MCP server with instance ───────────────────────────────────────────────────

  @typedoc """
  An in-process SDK MCP server config bundled with its live process reference.

  Returned by `createSdkMcpServer/1`.  Pass it to `query/1` via the
  `mcp_servers` option to register the server for that query.
  """
  @type mcp_sdk_server_config_with_instance :: %{
          required(:config) => CoreTypes.mcp_sdk_server_config(),
          required(:pid) => pid() | nil
        }

  # ── Query API ─────────────────────────────────────────────────────────────────

  @typedoc """
  Options for a one-shot `query/1` call.

  - `api_key` — Anthropic API key; defaults to `ANTHROPIC_API_KEY` env var.
  - `model` — model identifier.
  - `max_turns` — maximum agentic turns (default: unlimited).
  - `cwd` — working directory for tool execution.
  - `mcp_servers` — additional MCP servers to connect.
  - `permission_mode` — tool-use permission mode.
  - `system_prompt` — replace the default system prompt.
  - `append_system_prompt` — append to the default system prompt.
  - `allowed_tools` — allowlist of tool names.
  - `disallowed_tools` — denylist of tool names.
  - `thinking` — thinking / reasoning configuration.
  - `output_format` — structured output format.
  """
  @type options :: %{
          optional(:api_key) => String.t(),
          optional(:model) => String.t(),
          optional(:max_turns) => non_neg_integer(),
          optional(:cwd) => String.t(),
          optional(:mcp_servers) => [
            CoreTypes.mcp_server_config() | mcp_sdk_server_config_with_instance()
          ],
          optional(:permission_mode) => CoreTypes.permission_mode(),
          optional(:system_prompt) => String.t(),
          optional(:append_system_prompt) => String.t(),
          optional(:allowed_tools) => [String.t()],
          optional(:disallowed_tools) => [String.t()],
          optional(:thinking) => CoreTypes.thinking_config(),
          optional(:output_format) => CoreTypes.output_format()
        }

  @typedoc """
  A live query stream.

  Iterating over this stream yields `t:CoreTypes.sdk_message/0` values
  until the query completes or the stream is aborted.
  """
  @type query :: Enumerable.t()

  # ── Session API (v2, unstable) ────────────────────────────────────────────────

  @typedoc "Session creation options."
  @type sdk_session_options :: %{
          optional(:api_key) => String.t(),
          optional(:model) => String.t(),
          optional(:cwd) => String.t(),
          optional(:mcp_servers) => [
            CoreTypes.mcp_server_config() | mcp_sdk_server_config_with_instance()
          ],
          optional(:permission_mode) => CoreTypes.permission_mode(),
          optional(:system_prompt) => String.t(),
          optional(:append_system_prompt) => String.t()
        }

  @typedoc """
  A persistent multi-turn session.

  Created by `unstable_v2_createSession/1`, resumed by `unstable_v2_resumeSession/2`.
  """
  @type sdk_session :: %{
          required(:id) => String.t(),
          required(:send_message) => (String.t() -> query()),
          required(:abort) => (() -> :ok),
          required(:close) => (() -> :ok)
        }

  # ── Session inspection ─────────────────────────────────────────────────────────

  @typedoc "Summary information about a persisted session."
  @type sdk_session_info :: %{
          required(:id) => String.t(),
          required(:created_at) => DateTime.t(),
          optional(:last_activity_at) => DateTime.t(),
          optional(:cwd) => String.t(),
          optional(:model) => String.t()
        }

  @typedoc "A single message stored in a session."
  @type session_message :: %{
          required(:role) => :user | :assistant,
          required(:content) => String.t() | [map()],
          optional(:created_at) => DateTime.t()
        }

  # ── Session operation options ─────────────────────────────────────────────────

  @typedoc "Options for `listSessions`."
  @type list_sessions_options :: %{
          optional(:limit) => pos_integer(),
          optional(:before) => String.t(),
          optional(:after) => String.t()
        }

  @typedoc "Options for `getSessionInfo`."
  @type get_session_info_options :: %{required(:session_id) => String.t()}

  @typedoc "Options for `getSessionMessages`."
  @type get_session_messages_options :: %{
          required(:session_id) => String.t(),
          optional(:limit) => pos_integer(),
          optional(:before) => String.t()
        }

  @typedoc "Options for session mutation operations (e.g. archive, delete)."
  @type session_mutation_options :: %{required(:session_id) => String.t()}

  @typedoc "Options for forking an existing session."
  @type fork_session_options :: %{
          required(:session_id) => String.t(),
          optional(:message_id) => String.t()
        }

  @typedoc "Result of a fork-session operation."
  @type fork_session_result :: %{
          required(:new_session_id) => String.t()
        }
end
