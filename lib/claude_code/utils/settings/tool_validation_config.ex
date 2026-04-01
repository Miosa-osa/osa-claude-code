defmodule ClaudeCode.Utils.Settings.ToolValidationConfig do
  @moduledoc """
  Tool-specific permission-rule validation configuration.

  Mirrors `toolValidationConfig.ts`.  Most tools need no special configuration
  — basic validation works automatically.  Only tools with non-standard pattern
  requirements are listed here.
  """

  @type validation_result :: %{
          valid: boolean(),
          error: String.t() | nil,
          suggestion: String.t() | nil,
          examples: [String.t()] | nil
        }

  @type custom_validator :: (String.t() -> validation_result())

  # ---------------------------------------------------------------------------
  # File-pattern tools (accept *.ts, src/**, etc.)
  # ---------------------------------------------------------------------------

  @file_pattern_tools ~w[Read Write Edit Glob NotebookRead NotebookEdit]

  @doc "Returns true when `tool_name` accepts file glob patterns."
  @spec file_pattern_tool?(String.t()) :: boolean()
  def file_pattern_tool?(tool_name), do: tool_name in @file_pattern_tools

  # ---------------------------------------------------------------------------
  # Bash / wildcard tools
  # ---------------------------------------------------------------------------

  @bash_prefix_tools ~w[Bash]

  @doc "Returns true when `tool_name` uses Bash-style prefix / wildcard patterns."
  @spec bash_prefix_tool?(String.t()) :: boolean()
  def bash_prefix_tool?(tool_name), do: tool_name in @bash_prefix_tools

  # ---------------------------------------------------------------------------
  # Custom validators
  # ---------------------------------------------------------------------------

  @doc """
  Return a custom validator for `tool_name`, or `nil` if none is registered.
  """
  @spec get_custom_validation(String.t()) :: custom_validator() | nil
  def get_custom_validation("WebSearch"), do: &validate_web_search/1
  def get_custom_validation("WebFetch"), do: &validate_web_fetch/1
  def get_custom_validation(_), do: nil

  # ---------------------------------------------------------------------------
  # Private validators
  # ---------------------------------------------------------------------------

  defp validate_web_search(content) do
    if String.contains?(content, "*") or String.contains?(content, "?") do
      %{
        valid: false,
        error: "WebSearch does not support wildcards",
        suggestion: "Use exact search terms without * or ?",
        examples: ["WebSearch(claude ai)", "WebSearch(typescript tutorial)"]
      }
    else
      %{valid: true, error: nil, suggestion: nil, examples: nil}
    end
  end

  defp validate_web_fetch(content) do
    cond do
      String.contains?(content, "://") or String.starts_with?(content, "http") ->
        %{
          valid: false,
          error: "WebFetch permissions use domain format, not URLs",
          suggestion: ~S|Use "domain:hostname" format|,
          examples: ["WebFetch(domain:example.com)", "WebFetch(domain:github.com)"]
        }

      not String.starts_with?(content, "domain:") ->
        %{
          valid: false,
          error: ~S|WebFetch permissions must use "domain:" prefix|,
          suggestion: ~S|Use "domain:hostname" format|,
          examples: ["WebFetch(domain:example.com)", "WebFetch(domain:*.google.com)"]
        }

      true ->
        %{valid: true, error: nil, suggestion: nil, examples: nil}
    end
  end
end
