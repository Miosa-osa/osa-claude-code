defmodule ClaudeCode.Tool do
  @moduledoc """
  The Tool behaviour and shared helpers for the ClaudeCode tool system.

  Ported from: src/Tool.ts

  Every built-in tool implements this behaviour.  The behaviour covers
  _execution_, _permissions_, and _API shape_.  React-rendering methods, theme
  helpers, and UI-only callbacks from the TypeScript source have no Elixir
  equivalent and are omitted.

  ## Defining a tool

      defmodule ClaudeCode.Tools.Bash do
        use ClaudeCode.Tool

        @impl true
        def name, do: "Bash"

        @impl true
        def description, do: "Run a shell command and return its output"

        @impl true
        def input_schema do
          %{
            "type" => "object",
            "properties" => %{
              "command" => %{"type" => "string", "description" => "The shell command to run"}
            },
            "required" => ["command"]
          }
        end

        @impl true
        def execute(%{"command" => cmd}, context) do
          case System.shell(cmd, cd: Map.get(context, :working_directory, ".")) do
            {output, 0} -> {:ok, ClaudeCode.Tool.ok_result(output)}
            {output, _} -> {:error, output}
          end
        end

        # Override defaults as needed:
        @impl true
        def read_only?(_), do: false

        @impl true
        def destructive?(_), do: true

        @impl true
        def to_auto_classifier_input(%{"command" => cmd}), do: cmd
        def to_auto_classifier_input(_), do: ""
      end

  ## Permission flow

  1. `validate_input/2` — synchronous validation; returns `:ok` or
     `{:error, message, error_code}`.  The tool call is rejected with the
     message when this fails; the model is told why.
  2. `check_permissions/2` — tool-specific permission logic consulted _after_
     `validate_input/2` passes.  The general rules engine
     (`ClaudeCode.Permissions.Server`) evaluates `always_allow`, `always_deny`,
     and `always_ask` rules on top of what this callback returns.

  ## Tool result

  `execute/2` returns `{:ok, tool_result()}` or `{:error, reason}`.
  Build the result with `ok_result/2` for convenience:

      ClaudeCode.Tool.ok_result("output text")
      ClaudeCode.Tool.ok_result("output", new_messages: [...])

  ## ToolUseContext

  The `context` map passed to `execute/2` and `check_permissions/2` mirrors
  `ToolUseContext` from the TypeScript source.  See `t:tool_use_context/0` for
  the full shape.  Tools should treat it as an opaque, read-only snapshot of
  the current session state.

  ## Defaults

  `use ClaudeCode.Tool` injects safe, fail-closed defaults for every optional
  callback.  Override only what your tool needs to change.

  | Callback | Default |
  |---|---|
  | `aliases/0` | `[]` |
  | `validate_input/2` | `:ok` |
  | `check_permissions/2` | `:allow` |
  | `enabled?/0` | `true` |
  | `concurrency_safe?/1` | `false` |
  | `read_only?/1` | `false` |
  | `destructive?/1` | `false` |
  | `interrupt_behavior/0` | `:block` |
  | `max_result_size_bytes/0` | `1_000_000` |
  | `search_hint/0` | `nil` |
  | `to_auto_classifier_input/1` | `""` |
  | `get_path/1` | `nil` |
  | `always_load?/0` | `false` |
  | `should_defer?/0` | `false` |
  | `strict?/0` | `false` |
  """

  # ── Types ────────────────────────────────────────────────────────────────────

  @typedoc """
  JSON Schema object for the tool's input parameters.
  Must be `"type" => "object"` at the top level, matching `ToolInputJSONSchema`
  from the TypeScript source.
  """
  @type input_schema :: %{
          required(String.t()) => String.t(),
          optional(String.t()) => term()
        }

  @typedoc """
  Mirrors `ValidationResult` from Tool.ts.

  - `:ok` — input is valid; proceed to permission check
  - `{:error, message, error_code}` — input is invalid; tell the model `message`
  """
  @type validation_result ::
          :ok
          | {:error, String.t(), non_neg_integer()}

  @typedoc """
  Mirrors `PermissionResult` from the TypeScript source.

  - `:allow` — proceed without prompting the user
  - `:deny` — refuse the call; return an error to the model
  - `{:ask, prompt}` — show the user `prompt` and wait for approval
  - `{:allow, updated_input}` — proceed with a rewritten input map (hook override)
  """
  @type permission_result ::
          :allow
          | :deny
          | {:ask, String.t()}
          | {:allow, map()}

  @typedoc """
  The result returned by `execute/2`.

  - `:data` — the tool's output value; serialised into a `tool_result` API block
  - `:new_messages` — optional messages to append to the conversation thread
  - `:context_modifier` — optional 1-arity function to update the
    `tool_use_context` before the next turn (only honoured for non-concurrency-safe tools)
  - `:mcp_meta` — MCP protocol metadata passthrough (`_meta`, `structured_content`)
  """
  @type tool_result(data) :: %{
          required(:data) => data,
          optional(:new_messages) => [map()],
          optional(:context_modifier) => (tool_use_context() -> tool_use_context()),
          optional(:mcp_meta) => %{
            optional(:_meta) => map(),
            optional(:structured_content) => map()
          }
        }

  @typedoc "Generic tool result without constraining the data type."
  @type tool_result() :: tool_result(term())

  @typedoc """
  Permission mode.  Mirrors `PermissionMode` from `src/types/permissions.ts`.

  - `:default` — standard interactive prompting behaviour
  - `:accept_edits` — auto-approve file edits, prompt for shell commands
  - `:bypass_permissions` — auto-approve everything (no prompts)
  - `:plan` — plan-mode; destructive tools are blocked
  """
  @type permission_mode :: :default | :accept_edits | :bypass_permissions | :plan

  @typedoc """
  A per-source map of tool permission rules.
  Mirrors `ToolPermissionRulesBySource` from Tool.ts — a map from source name
  (e.g. `"settings.json"`) to a list of `{tool_pattern, rule_content | nil}` tuples.
  A `nil` rule_content represents a blanket rule with no sub-pattern (e.g. deny all Bash).
  """
  @type tool_permission_rules_by_source ::
          %{optional(String.t()) => [{String.t(), String.t() | nil}]}

  @typedoc """
  Mirrors `ToolPermissionContext` from Tool.ts (with `DeepImmutable` applied).

  - `:mode` — current permission mode
  - `:additional_working_directories` — extra CWDs registered by sub-agents
  - `:always_allow_rules` — rules that unconditionally allow a tool call
  - `:always_deny_rules` — rules that unconditionally deny a tool call
  - `:always_ask_rules` — rules that always prompt the user
  - `:is_bypass_permissions_mode_available` — whether bypass mode is unlocked
  - `:is_auto_mode_available` — whether auto-approve mode is available
  - `:stripped_dangerous_rules` — dangerous rules removed from the active set
  - `:should_avoid_permission_prompts` — when true, prompts are auto-denied
    (used by background agents that cannot show UI)
  - `:await_automated_checks_before_dialog` — wait for hook/classifier before
    showing the permission dialog (coordinator workers)
  - `:pre_plan_mode` — the mode active before plan mode was entered, used to
    restore state on plan mode exit
  """
  @type tool_permission_context :: %{
          required(:mode) => permission_mode(),
          required(:additional_working_directories) => %{optional(String.t()) => map()},
          required(:always_allow_rules) => tool_permission_rules_by_source(),
          required(:always_deny_rules) => tool_permission_rules_by_source(),
          required(:always_ask_rules) => tool_permission_rules_by_source(),
          required(:is_bypass_permissions_mode_available) => boolean(),
          optional(:is_auto_mode_available) => boolean(),
          optional(:stripped_dangerous_rules) => tool_permission_rules_by_source(),
          optional(:should_avoid_permission_prompts) => boolean(),
          optional(:await_automated_checks_before_dialog) => boolean(),
          optional(:pre_plan_mode) => permission_mode()
        }

  @typedoc """
  Progress data emitted by a running tool.  Mirrors `ToolProgressData` from
  `src/types/tools.ts`.  The `:type` atom identifies the specific tool variant.
  """
  @type tool_progress_data ::
          %{required(:type) => :bash_progress, optional(atom()) => term()}
          | %{required(:type) => :agent_tool_progress, optional(atom()) => term()}
          | %{required(:type) => :mcp_progress, optional(atom()) => term()}
          | %{required(:type) => :repl_tool_progress, optional(atom()) => term()}
          | %{required(:type) => :skill_tool_progress, optional(atom()) => term()}
          | %{required(:type) => :task_output_progress, optional(atom()) => term()}
          | %{required(:type) => :web_search_progress, optional(atom()) => term()}

  @typedoc """
  A progress notification envelope.  Mirrors `ToolProgress<P>` from Tool.ts.
  """
  @type tool_progress :: %{
          required(:tool_use_id) => String.t(),
          required(:data) => tool_progress_data()
        }

  @typedoc """
  Progress callback passed through `tool_use_context`.  The tool calls this
  periodically with intermediate status so the session can broadcast live output.
  """
  @type progress_callback :: (tool_progress() -> :ok)

  @typedoc """
  Query chain tracking for sub-agent depth accounting.
  Mirrors `QueryChainTracking` from Tool.ts.
  """
  @type query_chain_tracking :: %{
          required(:chain_id) => String.t(),
          required(:depth) => non_neg_integer()
        }

  @typedoc "File reading limits threaded through the context."
  @type file_reading_limits :: %{
          optional(:max_tokens) => pos_integer(),
          optional(:max_size_bytes) => pos_integer()
        }

  @typedoc "Glob result limits threaded through the context."
  @type glob_limits :: %{optional(:max_results) => pos_integer()}

  @typedoc "A recorded tool decision (accept/reject) from the current turn."
  @type tool_decision :: %{
          required(:source) => String.t(),
          required(:decision) => :accept | :reject,
          required(:timestamp) => integer()
        }

  @typedoc """
  Options bundle threaded through `tool_use_context`.
  Mirrors the `options` field of `ToolUseContext` in Tool.ts.
  """
  @type tool_use_options :: %{
          required(:model) => String.t(),
          required(:debug) => boolean(),
          required(:verbose) => boolean(),
          required(:is_non_interactive_session) => boolean(),
          optional(:mcp_clients) => [map()],
          optional(:mcp_resources) => map(),
          optional(:agent_definitions) => map(),
          optional(:max_budget_usd) => float(),
          optional(:custom_system_prompt) => String.t(),
          optional(:append_system_prompt) => String.t(),
          optional(:query_source) => String.t(),
          optional(:thinking_config) => map(),
          optional(:refresh_tools) => (() -> [module()])
        }

  @typedoc """
  The full execution context passed to every tool call.
  Mirrors `ToolUseContext` from Tool.ts, adapted for Elixir idioms:

  - `abort_ref` — `{:ok, pid}` of the owning Task (tool checks liveness) or
    `:none` when no abort is possible
  - `on_progress` — optional progress callback
  - `tool_permission_context` — current permission rules snapshot
  - MCP resources and clients passed via `options`
  """
  @type tool_use_context :: %{
          required(:options) => tool_use_options(),
          required(:abort_ref) => {:ok, pid()} | :none,
          required(:working_directory) => String.t(),
          optional(:tool_use_id) => String.t(),
          optional(:agent_id) => String.t(),
          optional(:agent_type) => String.t(),
          optional(:messages) => [map()],
          optional(:query_tracking) => query_chain_tracking(),
          optional(:file_reading_limits) => file_reading_limits(),
          optional(:glob_limits) => glob_limits(),
          optional(:tool_decisions) => %{optional(String.t()) => tool_decision()},
          optional(:content_replacement_state) => map(),
          optional(:rendered_system_prompt) => String.t(),
          optional(:preserve_tool_use_results) => boolean(),
          optional(:require_can_use_tool) => boolean(),
          optional(:critical_system_reminder_experimental) => String.t(),
          optional(:on_progress) => progress_callback(),
          optional(:on_compact_progress) => (map() -> :ok),
          optional(:tool_permission_context) => tool_permission_context()
        }

  # ── Behaviour callbacks ──────────────────────────────────────────────────────

  @doc """
  The canonical tool name as sent to the Anthropic API (e.g. `"Bash"`).
  Must be unique across all registered tools.
  """
  @callback name() :: String.t()

  @doc """
  Optional aliases for backward compatibility when a tool is renamed.
  The tool can be looked up by any of these names in addition to `name/0`.
  Defaults to `[]`.
  """
  @callback aliases() :: [String.t()]

  @doc """
  Human-facing description used by the model to decide when to call the tool.
  """
  @callback description() :: String.t()

  @doc """
  JSON Schema for the tool's input object, sent verbatim to the API.
  The top-level `"type"` MUST be `"object"`.
  """
  @callback input_schema() :: input_schema()

  @doc """
  Execute the tool with validated `params` and `context`.

  Returns `{:ok, tool_result()}` on success or `{:error, reason}` on failure.
  The `reason` is turned into an error `tool_result` block for the model.
  """
  @callback execute(params :: map(), context :: tool_use_context()) ::
              {:ok, tool_result()} | {:error, term()}

  @doc """
  Validate the raw input map before execution.

  Called before `check_permissions/2`.  If this returns `{:error, msg, code}`,
  the model receives `msg` and the call is aborted without prompting the user.
  Defaults to `:ok`.
  """
  @callback validate_input(params :: map(), context :: tool_use_context()) ::
              validation_result()

  @doc """
  Tool-specific permission check, called after `validate_input/2` passes.

  The general rules engine (`ClaudeCode.Permissions.Server`) applies
  `always_allow`, `always_deny`, and `always_ask` rules on top of whatever
  this callback returns.  Implement this for tool-local logic only.
  Defaults to `:allow`.
  """
  @callback check_permissions(params :: map(), context :: tool_use_context()) ::
              permission_result()

  @doc """
  Return `true` if this tool is available in the current environment.
  Feature-flagged tools return `false` when their flag is off.
  Defaults to `true`.
  """
  @callback enabled?() :: boolean()

  @doc """
  Return `true` if this call can safely run in parallel with other tool calls.
  Defaults to `false` (conservative).
  """
  @callback concurrency_safe?(params :: map()) :: boolean()

  @doc """
  Return `true` if this call does not mutate any state (read-only operations).
  Used to decide whether to skip the confirmation step in some permission modes.
  Defaults to `false` (conservative).
  """
  @callback read_only?(params :: map()) :: boolean()

  @doc """
  Return `true` if this call performs an irreversible operation (delete,
  overwrite, send).  Irreversible tools receive an extra confirmation step in
  `:accept_edits` mode.
  Defaults to `false`.
  """
  @callback destructive?(params :: map()) :: boolean()

  @doc """
  What happens when the user sends a new message while this tool is running.

  - `:cancel` — abort the tool and discard its result
  - `:block` — keep running; the new message waits until the tool finishes

  Defaults to `:block`.
  """
  @callback interrupt_behavior() :: :cancel | :block

  @doc """
  Maximum byte size of the tool result before it is persisted to disk and the
  model receives a path-based preview instead of the full content.

  Return `:infinity` for tools that must never be persisted (e.g. `FileRead`,
  where persisting creates a circular `Read → file → Read` loop).
  Defaults to `1_000_000` (1 MB).
  """
  @callback max_result_size_bytes() :: pos_integer() | :infinity

  @doc """
  Optional hint for `ToolSearch` keyword matching — a 3–10 word phrase
  describing the tool's capability using terms not already in the tool name.
  Return `nil` to skip.  Defaults to `nil`.
  """
  @callback search_hint() :: String.t() | nil

  @doc """
  Produce a compact string representation of the call for the auto-mode
  security classifier.  Return `""` to skip this tool in the classifier.
  Security-relevant tools must override this.
  Defaults to `""`.
  """
  @callback to_auto_classifier_input(params :: map()) :: String.t()

  @doc """
  The file-system path that this tool operates on, if applicable.
  Used by the permission system to match path-scoped rules.
  Return `nil` if not applicable.  Defaults to `nil`.
  """
  @callback get_path(params :: map()) :: String.t() | nil

  @doc """
  When `true`, this tool is always included in the API request even when
  tool deferral (`should_defer?/0`) is active.
  Defaults to `false`.
  """
  @callback always_load?() :: boolean()

  @doc """
  When `true`, this tool is deferred behind `ToolSearch` — its full schema is
  not included in the initial prompt and the model must call `ToolSearch`
  first.
  Defaults to `false`.
  """
  @callback should_defer?() :: boolean()

  @doc """
  When `true`, the Anthropic API applies strict schema validation for this
  tool's input.
  Defaults to `false`.
  """
  @callback strict?() :: boolean()

  @doc """
  When `true`, this tool is an MCP-sourced tool.
  Defaults to `false`.
  """
  @callback mcp?() :: boolean()

  @doc """
  MCP server/tool name metadata.  Present only for MCP tools.
  Return `nil` for built-in tools.
  """
  @callback mcp_info() :: %{server_name: String.t(), tool_name: String.t()} | nil

  # ── Optional callbacks ────────────────────────────────────────────────────────

  @optional_callbacks [
    aliases: 0,
    validate_input: 2,
    check_permissions: 2,
    enabled?: 0,
    concurrency_safe?: 1,
    read_only?: 1,
    destructive?: 1,
    interrupt_behavior: 0,
    max_result_size_bytes: 0,
    search_hint: 0,
    to_auto_classifier_input: 1,
    get_path: 1,
    always_load?: 0,
    should_defer?: 0,
    strict?: 0,
    mcp?: 0,
    mcp_info: 0
  ]

  # ── __using__ macro — inject safe defaults ────────────────────────────────────

  @doc false
  defmacro __using__(_opts) do
    quote do
      @behaviour ClaudeCode.Tool

      # Fail-closed defaults, mirroring TOOL_DEFAULTS from Tool.ts.

      @impl ClaudeCode.Tool
      def aliases, do: []

      @impl ClaudeCode.Tool
      def validate_input(_params, _context), do: :ok

      @impl ClaudeCode.Tool
      def check_permissions(_params, _context), do: :allow

      @impl ClaudeCode.Tool
      def enabled?, do: true

      @impl ClaudeCode.Tool
      def concurrency_safe?(_params), do: false

      @impl ClaudeCode.Tool
      def read_only?(_params), do: false

      @impl ClaudeCode.Tool
      def destructive?(_params), do: false

      @impl ClaudeCode.Tool
      def interrupt_behavior, do: :block

      @impl ClaudeCode.Tool
      def max_result_size_bytes, do: 1_000_000

      @impl ClaudeCode.Tool
      def search_hint, do: nil

      @impl ClaudeCode.Tool
      def to_auto_classifier_input(_params), do: ""

      @impl ClaudeCode.Tool
      def get_path(_params), do: nil

      @impl ClaudeCode.Tool
      def always_load?, do: false

      @impl ClaudeCode.Tool
      def should_defer?, do: false

      @impl ClaudeCode.Tool
      def strict?, do: false

      @impl ClaudeCode.Tool
      def mcp?, do: false

      @impl ClaudeCode.Tool
      def mcp_info, do: nil

      defoverridable [
        aliases: 0,
        validate_input: 2,
        check_permissions: 2,
        enabled?: 0,
        concurrency_safe?: 1,
        read_only?: 1,
        destructive?: 1,
        interrupt_behavior: 0,
        max_result_size_bytes: 0,
        search_hint: 0,
        to_auto_classifier_input: 1,
        get_path: 1,
        always_load?: 0,
        should_defer?: 0,
        strict?: 0,
        mcp?: 0,
        mcp_info: 0
      ]
    end
  end

  # ── Helper functions ──────────────────────────────────────────────────────────

  @doc """
  Build the API-ready `tool_definition` map for a tool module.

  This is the struct sent in the `tools` field of every Anthropic API request.
  The shape matches `ClaudeCode.Types.tool_definition/0`.

      iex> ClaudeCode.Tool.definition(ClaudeCode.Tools.Bash)
      %{name: "Bash", description: "Run a bash command", input_schema: %{...}}
  """
  @spec definition(module()) :: ClaudeCode.Types.tool_definition()
  def definition(tool_module) do
    %{
      name: tool_module.name(),
      description: tool_module.description(),
      input_schema: tool_module.input_schema()
    }
  end

  @doc """
  Return `true` if `tool_module` matches `name` — either its primary name or
  one of its aliases.

  Mirrors `toolMatchesName` from Tool.ts.

      iex> ClaudeCode.Tool.matches_name?(ClaudeCode.Tools.FileEdit, "str_replace_editor")
      true
  """
  @spec matches_name?(module(), String.t()) :: boolean()
  def matches_name?(tool_module, name) do
    tool_module.name() == name or name in tool_module.aliases()
  end

  @doc """
  Build a successful `tool_result` map.

  ## Examples

      iex> ClaudeCode.Tool.ok_result("hello world")
      %{data: "hello world"}

      iex> ClaudeCode.Tool.ok_result(%{files: []}, new_messages: [])
      %{data: %{files: []}, new_messages: []}
  """
  @spec ok_result(term(), keyword()) :: tool_result()
  def ok_result(data, opts \\ []) do
    %{data: data}
    |> maybe_put(:new_messages, Keyword.get(opts, :new_messages))
    |> maybe_put(:context_modifier, Keyword.get(opts, :context_modifier))
    |> maybe_put(:mcp_meta, Keyword.get(opts, :mcp_meta))
  end

  @doc """
  Build a `tool_result_block` content block suitable for the Anthropic API
  from the raw `data` returned by `execute/2`.

  - Binary data is wrapped in `[%{type: :text, text: data}]`
  - Pre-built content block lists are passed through unchanged
  - Maps and other terms are JSON-encoded then wrapped in a text block

  ## Example

      iex> ClaudeCode.Tool.to_result_block("file content", "toolu_01abc")
      %{
        type: :tool_result,
        tool_use_id: "toolu_01abc",
        content: [%{type: :text, text: "file content"}],
        is_error: false
      }
  """
  @spec to_result_block(term(), String.t()) :: ClaudeCode.Types.tool_result_block()
  def to_result_block(data, tool_use_id) do
    %{
      type: :tool_result,
      tool_use_id: tool_use_id,
      content: build_result_content(data),
      is_error: false
    }
  end

  @doc """
  Build an error `tool_result_block` from a failure reason.

  ## Example

      iex> ClaudeCode.Tool.to_error_block("command not found", "toolu_01abc")
      %{
        type: :tool_result,
        tool_use_id: "toolu_01abc",
        content: [%{type: :text, text: "command not found"}],
        is_error: true
      }
  """
  @spec to_error_block(term(), String.t()) :: ClaudeCode.Types.tool_result_block()
  def to_error_block(reason, tool_use_id) do
    %{
      type: :tool_result,
      tool_use_id: tool_use_id,
      content: [%{type: :text, text: error_to_string(reason)}],
      is_error: true
    }
  end

  @doc """
  Build an empty `ToolPermissionContext` with safe defaults.
  Mirrors `getEmptyToolPermissionContext` from Tool.ts.
  """
  @spec empty_permission_context() :: tool_permission_context()
  def empty_permission_context do
    %{
      mode: :default,
      additional_working_directories: %{},
      always_allow_rules: %{},
      always_deny_rules: %{},
      always_ask_rules: %{},
      is_bypass_permissions_mode_available: false
    }
  end

  @doc """
  Emit a progress notification through the callback stored in `context`.
  No-op when no callback is registered.
  """
  @spec emit_progress(tool_use_context(), String.t(), tool_progress_data()) :: :ok
  def emit_progress(context, tool_use_id, data) do
    case Map.get(context, :on_progress) do
      nil -> :ok
      callback -> callback.(%{tool_use_id: tool_use_id, data: data})
    end
  end

  @doc """
  Return `true` if the tool context indicates the current operation should be
  aborted.  Checks whether the owner process referenced by `abort_ref` is
  still alive.
  """
  @spec aborted?(tool_use_context()) :: boolean()
  def aborted?(%{abort_ref: {:ok, pid}}), do: not Process.alive?(pid)
  def aborted?(_context), do: false

  @doc """
  Dispatch a tool call to the appropriate module in `modules` by `name`.
  Returns `{:error, "Unknown tool: name"}` when no module matches.

  This is a convenience wrapper for callers that hold a raw list of modules
  rather than querying `ClaudeCode.ToolRegistry`.
  """
  @spec dispatch(String.t(), map(), tool_use_context(), [module()]) ::
          {:ok, tool_result()} | {:error, term()}
  def dispatch(name, params, context, modules) do
    case find_by_name(modules, name) do
      nil -> {:error, "Unknown tool: #{name}"}
      module -> module.execute(params, context)
    end
  end

  @doc """
  Find the first module in `modules` whose name or alias matches `name`.
  Returns `nil` when nothing matches.

  Mirrors `findToolByName` from Tool.ts.
  """
  @spec find_by_name([module()], String.t()) :: module() | nil
  def find_by_name(modules, name) do
    Enum.find(modules, fn m -> matches_name?(m, name) end)
  end

  # ── Private helpers ───────────────────────────────────────────────────────────

  defp build_result_content(data) when is_binary(data) do
    [%{type: :text, text: data}]
  end

  defp build_result_content(data) when is_list(data) do
    case data do
      [%{type: _} | _] -> data
      _ -> [%{type: :text, text: Jason.encode!(data)}]
    end
  end

  defp build_result_content(data) when is_map(data) do
    case Map.get(data, :type) do
      nil -> [%{type: :text, text: Jason.encode!(data)}]
      _ -> [data]
    end
  end

  defp build_result_content(nil), do: [%{type: :text, text: ""}]
  defp build_result_content(data), do: [%{type: :text, text: inspect(data)}]

  defp error_to_string(reason) when is_binary(reason), do: reason
  defp error_to_string(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp error_to_string({:error, msg}) when is_binary(msg), do: msg
  defp error_to_string(reason), do: inspect(reason)

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)
end
