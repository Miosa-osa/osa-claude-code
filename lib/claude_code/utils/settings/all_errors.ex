defmodule ClaudeCode.Utils.Settings.AllErrors do
  @moduledoc """
  Combines settings validation errors with MCP configuration errors.

  Mirrors `allErrors.ts`.  This module exists to break the circular dependency:

    Settings → MCP config → Settings

  By collecting both error sets here (a leaf that imports both but is imported
  by neither), the cycle is eliminated.
  """

  alias ClaudeCode.Utils.Settings.Settings

  @type settings_with_errors :: map()

  @doc """
  Return merged settings with all validation errors, including MCP config errors.

  Use this instead of `Settings.get_settings_with_errors/0` when you need the
  full error set (settings + MCP).
  """
  @spec get_settings_with_all_errors() :: settings_with_errors()
  def get_settings_with_all_errors do
    result = Settings.get_settings_with_errors()
    mcp_errors = collect_mcp_errors()

    %{
      settings: result.settings,
      errors: result.errors ++ mcp_errors
    }
  end

  defp collect_mcp_errors do
    scopes = [:user, :project, :local]

    Enum.flat_map(scopes, fn scope ->
      case function_exported?(ClaudeCode.Services.Mcp.Config, :get_mcp_configs_by_scope, 1) do
        true ->
          case ClaudeCode.Services.Mcp.Config.get_mcp_configs_by_scope(scope) do
            %{errors: errors} -> errors
            _ -> []
          end

        false ->
          []
      end
    end)
  end
end
