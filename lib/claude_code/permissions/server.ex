defmodule ClaudeCode.Permissions.Server do
  @moduledoc """
  Permission rules engine GenServer.

  Ported from:
    src/utils/permissions/permissions.ts
    src/utils/permissions/permissionsLoader.ts

  ## Architecture

  The server holds the current permission mode and all loaded permission rules
  in memory. It evaluates `check_permission/3` calls synchronously so callers
  can act on the result immediately.

  Rules are checked in priority order:

    1. **Deny rules** — if any deny rule matches, the action is immediately
       blocked, regardless of allow rules.
    2. **Ask rules** — if any ask rule matches, the action requires user
       confirmation.
    3. **Allow rules** — if any allow rule matches, the action is permitted
       without prompting.
    4. **Mode fallback** — if no rule matches, the decision falls back to the
       current permission mode:
         - `:bypass_permissions` / `:dont_ask` → `:allow`
         - `:plan` → `:deny` (no writes in plan mode)
         - `:accept_edits` → `:allow` for file edits, `:ask` for Bash
         - `:default` → `:ask` (prompt the user)

  ## Rule sources

  Rules are loaded from settings files at startup via `load_rules/1`.
  Additional rules can be added at runtime via `add_rule/1` (source `:session`)
  or `add_rules/2` for bulk inserts from a specific source.

  ## Usage

      # Check a Bash command
      ClaudeCode.Permissions.Server.check_permission("Bash", "git status", context)
      # => :allow

      # Allow "npm install" for this session
      ClaudeCode.Permissions.Server.add_rule(%Rule{
        tool: "Bash",
        pattern: "npm install",
        behavior: :allow,
        source: :session
      })

      # Load rules from a decoded settings JSON map
      ClaudeCode.Permissions.Server.load_rules(%{
        "allow" => ["Bash(git:*)"],
        "deny"  => ["Bash(rm -rf:*)"]
      })
  """

  use GenServer

  alias ClaudeCode.Permissions.Rules
  alias ClaudeCode.State.AppState
  require Logger

  @type permission_mode :: AppState.permission_mode()

  @type check_context :: %{
          optional(:working_dirs) => [String.t()],
          optional(:file_path) => String.t()
        }

  @type decision :: :allow | :deny | {:ask, String.t()}

  # ── GenServer state ───────────────────────────────────────────────────────

  defmodule State do
    @moduledoc false
    defstruct mode: :default,
              rules: [],
              managed_rules_only: false
  end

  # ── Client API ────────────────────────────────────────────────────────────

  @doc """
  Checks whether tool `tool_name` with argument `input` is permitted.

  `context` is an optional map that may include:
    - `:working_dirs` — list of allowed working dirs for filesystem tools
    - `:file_path` — resolved file path (for Write/Edit tools)

  Returns one of:
    - `:allow`              — proceed without prompting
    - `:deny`               — refuse the tool call
    - `{:ask, reason_msg}`  — present the permission prompt to the user

  ## Examples

      iex> ClaudeCode.Permissions.Server.check_permission("Bash", "git status", %{})
      :allow

      iex> ClaudeCode.Permissions.Server.check_permission("Write", "/etc/passwd", %{working_dirs: ["/home/user/project"]})
      :deny
  """
  @spec check_permission(String.t(), String.t() | nil, check_context()) :: decision()
  def check_permission(tool_name, input, context \\ %{}) do
    GenServer.call(__MODULE__, {:check_permission, tool_name, input, context})
  end

  @doc """
  Adds a single permission rule at runtime.

  Typically used for session-scoped grants from the permission prompt UI.
  """
  @spec add_rule(Rules.t()) :: :ok
  def add_rule(%Rules{} = rule) do
    GenServer.call(__MODULE__, {:add_rule, rule})
  end

  @doc """
  Adds multiple rules from a specific source.

  Useful for applying rules from CLI flags or a slash command.
  """
  @spec add_rules([Rules.t()]) :: :ok
  def add_rules(rules) when is_list(rules) do
    GenServer.call(__MODULE__, {:add_rules, rules})
  end

  @doc """
  Loads permission rules from a decoded settings permissions map.

  `permissions_map` should have the shape:

      %{
        "allow" => ["Bash(git:*)", "Read"],
        "deny"  => ["Bash(rm -rf *)"],
        "ask"   => ["Write"]
      }

  All previously loaded rules from the given `source` are replaced.
  """
  @spec load_rules(map(), Rules.source()) :: :ok
  def load_rules(permissions_map, source \\ :project_settings) when is_map(permissions_map) do
    GenServer.call(__MODULE__, {:load_rules, permissions_map, source})
  end

  @doc """
  Changes the active permission mode.
  """
  @spec set_mode(permission_mode()) :: :ok
  def set_mode(mode) when mode in [:default, :plan, :accept_edits, :bypass_permissions, :dont_ask] do
    GenServer.call(__MODULE__, {:set_mode, mode})
  end

  @doc """
  Returns the current permission mode.
  """
  @spec get_mode() :: permission_mode()
  def get_mode do
    GenServer.call(__MODULE__, :get_mode)
  end

  @doc """
  Returns all currently loaded rules.
  """
  @spec list_rules() :: [Rules.t()]
  def list_rules do
    GenServer.call(__MODULE__, :list_rules)
  end

  @doc """
  Removes all rules matching `tool_name` from source `:session`.

  Used to revoke a previously granted session permission.
  """
  @spec remove_session_rules(String.t()) :: :ok
  def remove_session_rules(tool_name) do
    GenServer.call(__MODULE__, {:remove_session_rules, tool_name})
  end

  # ── GenServer lifecycle ───────────────────────────────────────────────────

  @doc false
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(opts) do
    mode = Keyword.get(opts, :mode, :default)
    managed_only = Keyword.get(opts, :managed_rules_only, false)

    initial_rules = Rules.default_rules()

    state = %State{
      mode: mode,
      rules: initial_rules,
      managed_rules_only: managed_only
    }

    Logger.debug("[Permissions.Server] started mode=#{mode} default_rules=#{length(initial_rules)}")
    {:ok, state}
  end

  # ── handle_call ───────────────────────────────────────────────────────────

  @impl true
  def handle_call({:check_permission, tool_name, input, context}, _from, %State{} = s) do
    decision = evaluate(tool_name, input, context, s)
    {:reply, decision, s}
  end

  @impl true
  def handle_call({:add_rule, rule}, _from, %State{rules: rules} = s) do
    {:reply, :ok, %{s | rules: rules ++ [rule]}}
  end

  @impl true
  def handle_call({:add_rules, new_rules}, _from, %State{rules: rules} = s) do
    {:reply, :ok, %{s | rules: rules ++ new_rules}}
  end

  @impl true
  def handle_call({:load_rules, permissions_map, source}, _from, %State{rules: existing} = s) do
    # Drop existing rules from this source, then append the new ones
    kept = Enum.reject(existing, &(&1.source == source))
    parsed = parse_permissions_map(permissions_map, source)

    Logger.debug(
      "[Permissions.Server] load_rules source=#{source} added=#{length(parsed)} total=#{length(kept) + length(parsed)}"
    )

    {:reply, :ok, %{s | rules: kept ++ parsed}}
  end

  @impl true
  def handle_call({:set_mode, mode}, _from, s) do
    Logger.debug("[Permissions.Server] mode changed #{s.mode} → #{mode}")
    {:reply, :ok, %{s | mode: mode}}
  end

  @impl true
  def handle_call(:get_mode, _from, %State{mode: mode} = s) do
    {:reply, mode, s}
  end

  @impl true
  def handle_call(:list_rules, _from, %State{rules: rules} = s) do
    {:reply, rules, s}
  end

  @impl true
  def handle_call({:remove_session_rules, tool_name}, _from, %State{rules: rules} = s) do
    kept =
      Enum.reject(rules, fn r ->
        r.source == :session and r.tool == Rules.normalize_tool_name(tool_name)
      end)

    {:reply, :ok, %{s | rules: kept}}
  end

  # ── Decision logic ─────────────────────────────────────────────────────────

  # Main evaluation pipeline.
  # Priority: deny > ask > allow > mode_fallback
  defp evaluate(tool_name, input, context, %State{mode: mode, rules: rules}) do
    norm_tool = Rules.normalize_tool_name(tool_name)

    deny_rules = Enum.filter(rules, &(&1.behavior == :deny))
    ask_rules = Enum.filter(rules, &(&1.behavior == :ask))
    allow_rules = Enum.filter(rules, &(&1.behavior == :allow))

    cond do
      # 1. Any deny rule match → immediately blocked
      matches_any?(deny_rules, norm_tool, input) ->
        :deny

      # 2. Any ask rule match → prompt user
      matches_any?(ask_rules, norm_tool, input) ->
        {:ask, build_ask_reason(norm_tool, input, ask_rules)}

      # 3. Any allow rule match → proceed silently
      matches_any?(allow_rules, norm_tool, input) ->
        :allow

      # 4. Filesystem check for write operations
      write_tool?(norm_tool) ->
        check_filesystem_write(norm_tool, input, context)

      # 5. Mode-based fallback
      true ->
        mode_decision(mode, norm_tool)
    end
  end

  defp matches_any?(rules, tool_name, input) do
    Enum.any?(rules, &Rules.matches?(&1, tool_name, input))
  end

  # Tools that write to the filesystem — require stronger checks
  @write_tools ~w[Write Edit MultiEdit]

  defp write_tool?(tool_name), do: tool_name in @write_tools

  defp check_filesystem_write(tool_name, path, context) do
    working_dirs = Map.get(context, :working_dirs, [])
    file_path = Map.get(context, :file_path, path)
    actual_path = file_path || path || ""

    if actual_path == "" do
      {:ask, "#{tool_name} requires a file path"}
    else
      alias ClaudeCode.Permissions.Filesystem

      case Filesystem.check_write_path(actual_path, working_dirs) do
        :allowed ->
          # No blocking rule — still need mode decision
          {:ask, "Claude wants to edit '#{Path.basename(actual_path)}'"}

        {:blocked, reason} ->
          _ = tool_name
          _ = reason
          :deny
      end
    end
  end

  # Fallback decision when no rule matches
  defp mode_decision(:bypass_permissions, _tool), do: :allow
  defp mode_decision(:dont_ask, _tool), do: :allow
  defp mode_decision(:plan, _tool), do: :deny
  defp mode_decision(:accept_edits, tool) when tool in @write_tools, do: :allow
  defp mode_decision(:accept_edits, _tool), do: {:ask, "Claude wants to run a command"}
  defp mode_decision(:default, tool_name), do: {:ask, default_ask_message(tool_name)}

  defp default_ask_message(tool_name) do
    "Claude requested permission to use #{tool_name}"
  end

  defp build_ask_reason(tool_name, input, ask_rules) do
    matching = Enum.find(ask_rules, &Rules.matches?(&1, tool_name, input))

    if matching do
      rule_str = Rules.to_string(matching)
      "Permission rule '#{rule_str}' requires approval for this #{tool_name} command"
    else
      default_ask_message(tool_name)
    end
  end

  # ── Settings parsing ───────────────────────────────────────────────────────

  defp parse_permissions_map(map, source) do
    for {behavior_str, rule_strings} <- map,
        behavior = parse_behavior(behavior_str),
        behavior != nil,
        rule_string <- rule_strings,
        is_binary(rule_string) do
      case Rules.parse(rule_string, behavior, source) do
        {:ok, rule} ->
          rule

        {:error, reason} ->
          Logger.warning("[Permissions.Server] skipping malformed rule #{inspect(rule_string)}: #{reason}")
          nil
      end
    end
    |> Enum.reject(&is_nil/1)
  end

  defp parse_behavior("allow"), do: :allow
  defp parse_behavior("deny"), do: :deny
  defp parse_behavior("ask"), do: :ask
  defp parse_behavior(_), do: nil
end
