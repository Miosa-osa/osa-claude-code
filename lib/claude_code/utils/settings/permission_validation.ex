defmodule ClaudeCode.Utils.Settings.PermissionValidation do
  @moduledoc """
  Validates permission rule strings written in settings files.

  Mirrors `permissionValidation.ts`.  Rules follow a `ToolName(pattern)` syntax;
  MCP rules use `mcp__server__tool` format.
  """

  alias ClaudeCode.Utils.Settings.ToolValidationConfig

  @type validation_result :: %{
          valid: boolean(),
          error: String.t() | nil,
          suggestion: String.t() | nil,
          examples: [String.t()] | nil
        }

  @doc """
  Validate a single permission rule string.

  Returns a map with `:valid` boolean plus optional `:error`, `:suggestion`,
  and `:examples` fields.
  """
  @spec validate_permission_rule(String.t()) :: validation_result()
  def validate_permission_rule(rule) when is_binary(rule) do
    rule = String.trim(rule)

    if rule == "" do
      invalid("Permission rule cannot be empty")
    else
      check_parens(rule)
    end
  end

  # ---------------------------------------------------------------------------
  # Parenthesis checks
  # ---------------------------------------------------------------------------

  defp check_parens(rule) do
    open = count_unescaped(rule, ?()
    close = count_unescaped(rule, ?))

    cond do
      open != close ->
        invalid(
          "Mismatched parentheses",
          "Ensure all opening parentheses have matching closing parentheses"
        )

      has_unescaped_empty_parens?(rule) ->
        tool_name = rule |> String.split("(") |> hd()

        if tool_name == "" do
          invalid(
            "Empty parentheses with no tool name",
            "Specify a tool name before the parentheses"
          )
        else
          invalid(
            "Empty parentheses",
            ~s|Either specify a pattern or use just "#{tool_name}" without parentheses|,
            [tool_name, "#{tool_name}(some-pattern)"]
          )
        end

      true ->
        validate_rule_content(rule)
    end
  end

  # ---------------------------------------------------------------------------
  # Core validation dispatch
  # ---------------------------------------------------------------------------

  defp validate_rule_content(rule) do
    {tool_name, rule_content} = parse_rule(rule)

    cond do
      # MCP rules take priority
      mcp_rule?(tool_name) ->
        validate_mcp_rule(tool_name, rule_content, rule)

      tool_name == "" ->
        invalid("Tool name cannot be empty")

      not starts_with_uppercase?(tool_name) ->
        capitalized = capitalize(tool_name)

        invalid(
          "Tool names must start with uppercase",
          ~s|Use "#{capitalized}"|
        )

      true ->
        validate_standard_rule(tool_name, rule_content)
    end
  end

  # ---------------------------------------------------------------------------
  # MCP validation
  # ---------------------------------------------------------------------------

  defp validate_mcp_rule(tool_name, rule_content, raw_rule) do
    has_parens = count_unescaped(raw_rule, ?() > 0

    if rule_content != nil or has_parens do
      server_name = extract_mcp_server_name(tool_name)

      invalid(
        "MCP rules do not support patterns in parentheses",
        ~s|Use "#{tool_name}" without parentheses, or use "mcp__#{server_name}__*" for all tools|,
        Enum.reject(
          [
            "mcp__#{server_name}",
            "mcp__#{server_name}__*"
          ],
          &(&1 == nil)
        )
      )
    else
      ok()
    end
  end

  defp mcp_rule?(tool_name), do: String.starts_with?(tool_name, "mcp__")

  defp extract_mcp_server_name(tool_name) do
    tool_name
    |> String.split("__")
    |> Enum.at(1, "server")
  end

  # ---------------------------------------------------------------------------
  # Standard tool validation
  # ---------------------------------------------------------------------------

  defp validate_standard_rule(tool_name, rule_content) do
    # Custom validator check first
    with nil <- apply_custom_validation(tool_name, rule_content),
         nil <- apply_bash_validation(tool_name, rule_content),
         nil <- apply_file_validation(tool_name, rule_content) do
      ok()
    else
      result -> result
    end
  end

  defp apply_custom_validation(tool_name, rule_content) when rule_content != nil do
    case ToolValidationConfig.get_custom_validation(tool_name) do
      nil -> nil
      validator -> check_validator(validator.(rule_content))
    end
  end

  defp apply_custom_validation(_, _), do: nil

  defp check_validator(%{valid: true}), do: nil
  defp check_validator(result), do: result

  defp apply_bash_validation(tool_name, rule_content)
       when rule_content != nil do
    if ToolValidationConfig.bash_prefix_tool?(tool_name) do
      validate_bash_content(tool_name, rule_content)
    end
  end

  defp apply_bash_validation(_, _), do: nil

  defp validate_bash_content(_tool_name, content) do
    cond do
      String.contains?(content, ":*") and not String.ends_with?(content, ":*") ->
        invalid(
          "The :* pattern must be at the end",
          "Move :* to the end for prefix matching, or use * for wildcard matching",
          [
            "Bash(npm run:*) - prefix matching (legacy)",
            "Bash(npm run *) - wildcard matching"
          ]
        )

      content == ":*" ->
        invalid(
          "Prefix cannot be empty before :*",
          "Specify a command prefix before :*",
          ["Bash(npm:*)", "Bash(git:*)"]
        )

      true ->
        nil
    end
  end

  defp apply_file_validation(tool_name, rule_content)
       when rule_content != nil do
    if ToolValidationConfig.file_pattern_tool?(tool_name) do
      validate_file_content(tool_name, rule_content)
    end
  end

  defp apply_file_validation(_, _), do: nil

  defp validate_file_content(tool_name, content) do
    cond do
      String.contains?(content, ":*") ->
        invalid(
          ~S|The ":*" syntax is only for Bash prefix rules|,
          ~S|Use glob patterns like "*" or "**" for file matching|,
          [
            "#{tool_name}(*.ts) - matches .ts files",
            "#{tool_name}(src/**) - matches all files in src",
            "#{tool_name}(**/*.test.ts) - matches test files"
          ]
        )

      String.contains?(content, "*") and
          not wildcard_at_boundary?(content) and
          not String.contains?(content, "**") ->
        invalid(
          "Wildcard placement might be incorrect",
          "Wildcards are typically used at path boundaries",
          [
            "#{tool_name}(*.js) - all .js files",
            "#{tool_name}(src/*) - all files directly in src",
            "#{tool_name}(src/**) - all files recursively in src"
          ]
        )

      true ->
        nil
    end
  end

  # ---------------------------------------------------------------------------
  # Parsing helpers
  # ---------------------------------------------------------------------------

  @doc """
  Parse a rule string into `{tool_name, rule_content_or_nil}`.

  `rule_content` is `nil` when there are no parentheses.
  """
  @spec parse_rule(String.t()) :: {String.t(), String.t() | nil}
  def parse_rule(rule) do
    case String.split(rule, "(", parts: 2) do
      [tool_name] ->
        {tool_name, nil}

      [tool_name, rest] ->
        # Strip trailing ")"
        content = rest |> String.trim_trailing(")") |> String.trim_trailing(")")
        # A standalone "*" is normalised to nil (wildcard = "all tools")
        content = if content == "*", do: nil, else: content
        {tool_name, content}
    end
  end

  # ---------------------------------------------------------------------------
  # Character utilities (escape-aware)
  # ---------------------------------------------------------------------------

  defp count_unescaped(str, char) do
    str
    |> String.graphemes()
    |> Enum.with_index()
    |> Enum.count(fn {c, i} ->
      c == <<char>> and not escaped?(str, i)
    end)
  end

  defp has_unescaped_empty_parens?(str) do
    graphemes = String.graphemes(str)

    graphemes
    |> Enum.with_index()
    |> Enum.any?(fn
      {"(", i} ->
        next = Enum.at(graphemes, i + 1)
        next == ")" and not escaped?(str, i)

      _ ->
        false
    end)
  end

  defp escaped?(str, index) when index > 0 do
    # Count backslashes immediately preceding index
    preceding =
      str
      |> String.slice(0, index)
      |> String.reverse()
      |> String.to_charlist()
      |> Enum.take_while(&(&1 == ?\\))
      |> length()

    rem(preceding, 2) != 0
  end

  defp escaped?(_, 0), do: false

  defp wildcard_at_boundary?(content) do
    Regex.match?(~r/^\*|\*$|\*\*|\/\*|\*\.|\*\)/, content)
  end

  defp starts_with_uppercase?(<<char, _::binary>>) when char in ?A..?Z, do: true
  defp starts_with_uppercase?(_), do: false

  defp capitalize(<<char, rest::binary>>) when char in ?a..?z,
    do: <<char - 32>> <> rest

  defp capitalize(str), do: str

  # ---------------------------------------------------------------------------
  # Result builders
  # ---------------------------------------------------------------------------

  defp ok, do: %{valid: true, error: nil, suggestion: nil, examples: nil}

  defp invalid(error, suggestion \\ nil, examples \\ nil),
    do: %{valid: false, error: error, suggestion: suggestion, examples: examples}
end
