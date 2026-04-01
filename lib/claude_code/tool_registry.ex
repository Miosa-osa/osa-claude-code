defmodule ClaudeCode.ToolRegistry do
  @moduledoc """
  GenServer that holds all available tool modules and serves them to the query
  engine and permission system.

  Ported from: src/tools.ts (`getAllBaseTools`, `getTools`, `assembleToolPool`,
  `filterToolsByDenyRules`).

  ## Responsibilities

  - Maintains the authoritative ordered list of built-in tool modules
  - Allows MCP tools (registered as plain map entries) to be added at runtime
  - Answers lookup queries by name or alias (`get_tool/1`)
  - Generates the `tool_definitions` list for every Anthropic API request
  - Filters tools against deny rules from `ClaudeCode.Permissions.Server`

  ## Built-in tools

  All built-in modules are registered automatically during `start_link/1` via
  `init/1`.  MCP tools are added later via `register_mcp_tool/1` when
  `ClaudeCode.MCP.Supervisor` establishes a server connection.

  ## Tool representation

  Built-in tools are stored as bare module atoms.  MCP tools (which are not
  Elixir modules) are stored as plain maps that satisfy the same shape that
  `ClaudeCode.Tool.definition/1` would produce, plus an extra `:mcp_info` key:

      %{
        name: "mcp__my_server__my_tool",
        description: "…",
        input_schema: %{"type" => "object", "properties" => %{…}},
        mcp_info: %{server_name: "my_server", tool_name: "my_tool"}
      }

  ## Usage

      # Get a built-in tool module by name
      {:ok, module} = ClaudeCode.ToolRegistry.get_tool("Bash")

      # Get all definitions for the API (respects deny rules)
      defs = ClaudeCode.ToolRegistry.tool_definitions(permission_ctx)

      # Register an MCP tool at runtime
      ClaudeCode.ToolRegistry.register_mcp_tool(%{
        name: "mcp__my_server__search",
        description: "Search via MCP",
        input_schema: %{"type" => "object", "properties" => %{}},
        mcp_info: %{server_name: "my_server", tool_name: "search"}
      })
  """

  use GenServer
  require Logger

  alias ClaudeCode.Tool

  # ── Types ─────────────────────────────────────────────────────────────────────

  @type tool_entry :: module() | mcp_tool_entry()

  @typedoc """
  Map-based entry for MCP tools that have no corresponding Elixir module.
  """
  @type mcp_tool_entry :: %{
          required(:name) => String.t(),
          required(:description) => String.t(),
          required(:input_schema) => map(),
          required(:mcp_info) => %{server_name: String.t(), tool_name: String.t()},
          optional(:search_hint) => String.t() | nil,
          optional(:always_load) => boolean(),
          optional(:should_defer) => boolean()
        }

  @type state :: %{
          required(:built_ins) => [module()],
          required(:mcp_tools) => [mcp_tool_entry()]
        }

  # ── Built-in tool modules ─────────────────────────────────────────────────────

  # Listed in the same order as `getAllBaseTools()` in src/tools.ts.
  # Modules that are feature-flagged or platform-specific are conditionally
  # included via `enabled?/0` rather than compile-time guards — this keeps
  # the registry simple and avoids a secondary conditional registration path.
  @built_in_modules [
    ClaudeCode.Tools.Agent,
    ClaudeCode.Tools.TaskOutput,
    ClaudeCode.Tools.Bash,
    ClaudeCode.Tools.Glob,
    ClaudeCode.Tools.Grep,
    ClaudeCode.Tools.ExitPlanMode,
    ClaudeCode.Tools.FileRead,
    ClaudeCode.Tools.FileEdit,
    ClaudeCode.Tools.FileWrite,
    ClaudeCode.Tools.NotebookEdit,
    ClaudeCode.Tools.WebFetch,
    ClaudeCode.Tools.TodoWrite,
    ClaudeCode.Tools.WebSearch,
    ClaudeCode.Tools.TaskStop,
    ClaudeCode.Tools.AskUserQuestion,
    ClaudeCode.Tools.Skill,
    ClaudeCode.Tools.EnterPlanMode,
    ClaudeCode.Tools.SendMessage,
    ClaudeCode.Tools.Brief,
    ClaudeCode.Tools.ListMcpResources,
    ClaudeCode.Tools.ReadMcpResource,
    ClaudeCode.Tools.ToolSearch,
    # Additional tools
    # Task management
    ClaudeCode.Tools.TaskCreate,
    ClaudeCode.Tools.TaskGet,
    ClaudeCode.Tools.TaskList,
    ClaudeCode.Tools.TaskUpdate,
    # Configuration
    ClaudeCode.Tools.Config,
    # LSP
    ClaudeCode.Tools.LSP,
    # MCP
    ClaudeCode.Tools.MCPTool,
    ClaudeCode.Tools.McpAuthTool,
    # Platform-specific shells
    ClaudeCode.Tools.PowerShell,
    ClaudeCode.Tools.REPL,
    # Scheduling
    ClaudeCode.Tools.ScheduleCron,
    # Team management
    ClaudeCode.Tools.TeamCreate,
    ClaudeCode.Tools.TeamDelete,
    # Worktree navigation
    ClaudeCode.Tools.EnterWorktree,
    ClaudeCode.Tools.ExitWorktree,
    # Miscellaneous
    ClaudeCode.Tools.RemoteTrigger,
    ClaudeCode.Tools.Sleep,
    ClaudeCode.Tools.SyntheticOutput
  ]

  # ── Public API ────────────────────────────────────────────────────────────────

  @doc """
  Start the ToolRegistry GenServer and link it to the calling process.
  Registered under the name `ClaudeCode.ToolRegistry`.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Register a built-in tool module.

  The module must implement the `ClaudeCode.Tool` behaviour.  Duplicate
  registrations (same name) are silently ignored — the first registration wins,
  matching the precedence of built-ins over MCP tools in `assembleToolPool`.
  """
  @spec register_tool(module()) :: :ok
  def register_tool(module) when is_atom(module) do
    GenServer.call(__MODULE__, {:register_tool, module})
  end

  @doc """
  Register an MCP tool.

  MCP tools do not correspond to Elixir modules; they are represented as plain
  maps.  If a tool with the same name is already registered (built-in or MCP),
  the registration is ignored — built-ins take precedence.
  """
  @spec register_mcp_tool(mcp_tool_entry()) :: :ok
  def register_mcp_tool(%{name: _} = tool_map) do
    GenServer.call(__MODULE__, {:register_mcp_tool, tool_map})
  end

  @doc """
  Remove an MCP tool by name.  No-op when the tool is not registered.
  """
  @spec unregister_mcp_tool(String.t()) :: :ok
  def unregister_mcp_tool(name) when is_binary(name) do
    GenServer.call(__MODULE__, {:unregister_mcp_tool, name})
  end

  @doc """
  Get a tool entry by name or alias.

  Returns `{:ok, module()}` for built-in tools and
  `{:ok, mcp_tool_entry()}` for MCP tools.
  Returns `{:error, :not_found}` when no tool matches.

  Mirrors `findToolByName` from Tool.ts.
  """
  @spec get_tool(String.t()) :: {:ok, tool_entry()} | {:error, :not_found}
  def get_tool(name) when is_binary(name) do
    GenServer.call(__MODULE__, {:get_tool, name})
  end

  @doc """
  List all registered tool entries (built-ins + MCP, in registration order).
  Only returns tools whose `enabled?/0` returns `true` for module tools.
  MCP tools are always considered enabled.
  """
  @spec list_tools() :: [tool_entry()]
  def list_tools do
    GenServer.call(__MODULE__, :list_tools)
  end

  @doc """
  Return the list of `tool_definition` maps for every enabled tool.

  This is the list sent in the `tools` field of every Anthropic API request.
  Pass a `ClaudeCode.Tool.tool_permission_context/0` to also filter out tools
  that are blanket-denied by the current deny rules.

  Mirrors `assembleToolPool` + `filterToolsByDenyRules` from tools.ts.
  """
  @spec tool_definitions(Tool.tool_permission_context() | nil) ::
          [ClaudeCode.Types.tool_definition()]
  def tool_definitions(permission_context \\ nil) do
    GenServer.call(__MODULE__, {:tool_definitions, permission_context})
  end

  @doc """
  Return a list of all enabled built-in tool modules.
  Equivalent to `getAllBaseTools()` from tools.ts filtered by `enabled?/0`.
  """
  @spec list_built_ins() :: [module()]
  def list_built_ins do
    GenServer.call(__MODULE__, :list_built_ins)
  end

  @doc """
  Return a list of all registered MCP tool entries.
  """
  @spec list_mcp_tools() :: [mcp_tool_entry()]
  def list_mcp_tools do
    GenServer.call(__MODULE__, :list_mcp_tools)
  end

  # ── GenServer implementation ──────────────────────────────────────────────────

  @impl true
  def init(_opts) do
    # Register all built-in modules whose module is actually compiled.
    # This gracefully handles the case where optional tool modules have not yet
    # been created — they simply won't be registered.
    built_ins =
      @built_in_modules
      |> Enum.filter(&module_compiled?/1)
      |> Enum.uniq_by(fn m -> m.name() end)

    Logger.debug(
      "[ToolRegistry] Initialized with #{length(built_ins)} built-in tool(s): " <>
        Enum.map_join(built_ins, ", ", & &1.name())
    )

    {:ok, %{built_ins: built_ins, mcp_tools: []}}
  end

  @impl true
  def handle_call({:register_tool, module}, _from, state) do
    name = module.name()

    if already_registered?(state, name) do
      Logger.debug("[ToolRegistry] Skipping duplicate registration for #{name}")
      {:reply, :ok, state}
    else
      built_ins = state.built_ins ++ [module]
      Logger.debug("[ToolRegistry] Registered built-in tool: #{name}")
      {:reply, :ok, %{state | built_ins: built_ins}}
    end
  end

  @impl true
  def handle_call({:register_mcp_tool, %{name: name} = tool_map}, _from, state) do
    if already_registered?(state, name) do
      Logger.debug("[ToolRegistry] Skipping MCP tool #{name} — name already taken by a built-in")
      {:reply, :ok, state}
    else
      mcp_tools = state.mcp_tools ++ [tool_map]
      Logger.debug("[ToolRegistry] Registered MCP tool: #{name}")
      {:reply, :ok, %{state | mcp_tools: mcp_tools}}
    end
  end

  @impl true
  def handle_call({:unregister_mcp_tool, name}, _from, state) do
    mcp_tools = Enum.reject(state.mcp_tools, fn t -> t.name == name end)
    {:reply, :ok, %{state | mcp_tools: mcp_tools}}
  end

  @impl true
  def handle_call({:get_tool, name}, _from, state) do
    result =
      find_built_in(state.built_ins, name) ||
        find_mcp(state.mcp_tools, name)

    case result do
      nil -> {:reply, {:error, :not_found}, state}
      entry -> {:reply, {:ok, entry}, state}
    end
  end

  @impl true
  def handle_call(:list_tools, _from, state) do
    built_ins = Enum.filter(state.built_ins, & &1.enabled?())
    {:reply, built_ins ++ state.mcp_tools, state}
  end

  @impl true
  def handle_call(:list_built_ins, _from, state) do
    built_ins = Enum.filter(state.built_ins, & &1.enabled?())
    {:reply, built_ins, state}
  end

  @impl true
  def handle_call(:list_mcp_tools, _from, state) do
    {:reply, state.mcp_tools, state}
  end

  @impl true
  def handle_call({:tool_definitions, permission_context}, _from, state) do
    built_ins = Enum.filter(state.built_ins, & &1.enabled?())
    all_entries = built_ins ++ state.mcp_tools

    filtered =
      if permission_context do
        filter_by_deny_rules(all_entries, permission_context)
      else
        all_entries
      end

    defs = Enum.map(filtered, &entry_to_definition/1)
    {:reply, defs, state}
  end

  # ── Filtering ─────────────────────────────────────────────────────────────────

  @doc """
  Filter `entries` by removing any tool that is blanket-denied by the deny
  rules in `permission_context`.

  A "blanket deny" is a rule with a `nil` rule_content — it matches the whole
  tool name without any sub-pattern (e.g. deny everything from `mcp__server`
  prefix, or deny all `Bash` calls).

  Mirrors `filterToolsByDenyRules` from tools.ts.
  """
  @spec filter_by_deny_rules([tool_entry()], Tool.tool_permission_context()) :: [tool_entry()]
  def filter_by_deny_rules(entries, %{always_deny_rules: deny_rules}) do
    Enum.reject(entries, fn entry ->
      name = entry_name(entry)
      mcp_info = entry_mcp_info(entry)
      blanket_denied?(deny_rules, name, mcp_info)
    end)
  end

  def filter_by_deny_rules(entries, _no_deny_rules), do: entries

  # ── Private helpers ───────────────────────────────────────────────────────────

  # Check whether any source in `deny_rules` has a blanket rule matching
  # the given tool name (or its MCP server prefix).
  defp blanket_denied?(deny_rules, name, mcp_info) do
    Enum.any?(deny_rules, fn {_source, rules} ->
      Enum.any?(rules, fn {pattern, rule_content} ->
        rule_content == nil and tool_name_matches_pattern?(name, pattern, mcp_info)
      end)
    end)
  end

  # Matches:
  #   - Exact tool name match:  "Bash" matches "Bash"
  #   - MCP server prefix:      "mcp__server" matches "mcp__server__any_tool"
  defp tool_name_matches_pattern?(name, pattern, _mcp_info) do
    name == pattern or String.starts_with?(name, pattern <> "__")
  end

  defp find_built_in(built_ins, name) do
    Enum.find(built_ins, fn m ->
      Tool.matches_name?(m, name)
    end)
  end

  defp find_mcp(mcp_tools, name) do
    Enum.find(mcp_tools, fn %{name: n} -> n == name end)
  end

  defp already_registered?(%{built_ins: built_ins, mcp_tools: mcp_tools}, name) do
    Enum.any?(built_ins, fn m -> Tool.matches_name?(m, name) end) or
      Enum.any?(mcp_tools, fn %{name: n} -> n == name end)
  end

  defp entry_to_definition(module) when is_atom(module) do
    Tool.definition(module)
  end

  defp entry_to_definition(%{name: name, description: desc, input_schema: schema}) do
    %{name: name, description: desc, input_schema: schema}
  end

  defp entry_name(module) when is_atom(module), do: module.name()
  defp entry_name(%{name: name}), do: name

  defp entry_mcp_info(module) when is_atom(module), do: module.mcp_info()
  defp entry_mcp_info(%{mcp_info: info}), do: info
  defp entry_mcp_info(_), do: nil

  defp module_compiled?(module) do
    Code.ensure_loaded?(module) and function_exported?(module, :name, 0)
  end
end
