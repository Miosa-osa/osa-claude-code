defmodule ClaudeCode.Commands.Permissions do
  @moduledoc """
  `/permissions` (alias: `/allowed-tools`) — manage tool permission rules.

  Ported from:
    src/commands/permissions/index.ts
    src/commands/permissions/permissions.tsx

  The TS source renders `<PermissionRuleList>` which lets the user view and
  remove existing allow/deny rules, and optionally retry previously denied
  tool calls.

  In this Elixir port `call/1` returns the current permission rule lists so
  the CLI layer can render them.  Helper functions `add_rule/3`,
  `remove_rule/2`, and `retry_denials/1` apply mutations and build the
  retry message, respectively.

  ## Rule sources

  Rules come from multiple sources (settings files, CLI args, session grants).
  See `ClaudeCode.Permissions.Rules` for the rule struct and matching logic.
  See `ClaudeCode.Permissions.Server` for the runtime rule store.
  """

  alias ClaudeCode.Permissions.Rules
  alias ClaudeCode.Permissions.Server, as: PermServer
  alias ClaudeCode.Utils.Config

  @name "permissions"
  @aliases ["allowed-tools"]
  @description "Manage allow & deny tool permission rules"
  @type_tag :local_jsx

  # ── Metadata ──────────────────────────────────────────────────────────────

  @spec name() :: String.t()
  def name, do: @name

  @spec aliases() :: [String.t()]
  def aliases, do: @aliases

  @spec description() :: String.t()
  def description, do: @description

  @spec type() :: atom()
  def type, do: @type_tag

  # ── Implementation ────────────────────────────────────────────────────────

  @doc """
  Return all current permission rules grouped by behaviour.

  Returns:
    * `:allow_rules` — list of `Rules.t()` with `behaviour: :allow`
    * `:deny_rules`  — list of `Rules.t()` with `behaviour: :deny`
    * `:ask_rules`   — list of `Rules.t()` with `behaviour: :ask`
  """
  @spec call(keyword()) :: {:ok, map()}
  def call(_opts \\ []) do
    all_rules = PermServer.list_rules()

    grouped = Enum.group_by(all_rules, & &1.behaviour)

    result = %{
      allow_rules: Map.get(grouped, :allow, []),
      deny_rules: Map.get(grouped, :deny, []),
      ask_rules: Map.get(grouped, :ask, [])
    }

    {:ok, result}
  end

  @doc """
  Add a permission rule.

  `behaviour` must be `:allow`, `:deny`, or `:ask`.
  `rule_string` is a tool rule such as `"Bash(git:*)"` or `"Edit"`.

  The rule is persisted to the local settings file via
  `ClaudeCode.Utils.Config.save_project_config/2`.
  """
  @spec add_rule(atom(), String.t(), String.t() | nil) ::
          {:ok, Rules.t()} | {:error, String.t()}
  def add_rule(behaviour, rule_string, project_path \\ nil)
      when behaviour in [:allow, :deny, :ask] do
    case Rules.parse(rule_string) do
      {:ok, rule} ->
        full_rule = %{rule | behaviour: behaviour, source: :command}
        PermServer.add_rule(full_rule)
        persist_rule(behaviour, rule_string, project_path)
        {:ok, full_rule}

      {:error, reason} ->
        {:error, "Invalid rule #{inspect(rule_string)}: #{reason}"}
    end
  end

  @doc """
  Remove a permission rule by its string representation.

  Removes from the runtime store and from the persisted project config.
  """
  @spec remove_rule(String.t(), String.t() | nil) :: :ok | {:error, String.t()}
  def remove_rule(rule_string, project_path \\ nil) do
    PermServer.remove_rule(rule_string)
    unpersist_rule(rule_string, project_path)
    :ok
  end

  @doc """
  Build a retry message for a list of previously denied tool commands.

  Mirrors `createPermissionRetryMessage/1` from `src/utils/messages.ts`.
  The returned map can be appended to the session message list to cause
  the model to re-attempt the denied operations.
  """
  @spec retry_denials([String.t()]) :: map()
  def retry_denials(commands) when is_list(commands) do
    tool_list = Enum.join(commands, "\n")

    %{
      role: "user",
      content: [
        %{
          type: "text",
          text:
            "The following tool calls were denied. Now that permissions have been updated, please retry them:\n#{tool_list}"
        }
      ]
    }
  end

  # ── Private helpers ────────────────────────────────────────────────────────

  @spec persist_rule(atom(), String.t(), String.t() | nil) :: :ok
  defp persist_rule(behaviour, rule_string, project_path) do
    key =
      case behaviour do
        :allow -> :allowed_tools
        :deny -> :denied_tools
        :ask -> :ask_tools
      end

    Config.save_project_config(project_path, fn proj ->
      existing = Map.get(proj, key, [])

      if rule_string in existing do
        proj
      else
        Map.put(proj, key, existing ++ [rule_string])
      end
    end)

    :ok
  end

  @spec unpersist_rule(String.t(), String.t() | nil) :: :ok
  defp unpersist_rule(rule_string, project_path) do
    for key <- [:allowed_tools, :denied_tools, :ask_tools] do
      Config.save_project_config(project_path, fn proj ->
        existing = Map.get(proj, key, [])
        Map.put(proj, key, List.delete(existing, rule_string))
      end)
    end

    :ok
  end
end
