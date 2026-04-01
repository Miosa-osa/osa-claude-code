defmodule ClaudeCode.Utils.Permissions.PermissionRuleParser do
  @moduledoc """
  Parsing and serialisation of permission rule strings.

  Ported from: src/utils/permissions/permissionRuleParser.ts

  Permission rules are stored and transmitted as strings with the format:

      ToolName
      ToolName(content)

  Parentheses inside the `content` portion must be escaped with a backslash:

      Bash(python -c "print\\(1\\)")

  Backslashes themselves must be doubled:

      Bash(echo "test\\\\\\\\nvalue")

  The parser also resolves legacy tool-name aliases via
  `normalize_legacy_tool_name/1`.

  ## Legacy aliases

  Some tools were renamed over time.  The canonical form is always returned
  from `from_string/1` regardless of which name was stored:

  | Legacy name       | Canonical name      |
  |-------------------|---------------------|
  | Task              | Agent               |
  | KillShell         | TaskStop            |
  | AgentOutputTool   | TaskOutput          |
  | BashOutputTool    | TaskOutput          |
  """

  @type rule_value :: %{tool_name: String.t(), rule_content: String.t() | nil}

  # ── Legacy name aliases ───────────────────────────────────────────────────

  @legacy_tool_name_aliases %{
    "Task" => "Agent",
    "KillShell" => "TaskStop",
    "AgentOutputTool" => "TaskOutput",
    "BashOutputTool" => "TaskOutput"
  }

  @doc """
  Resolves a legacy tool name to its current canonical name.
  Returns the input unchanged if no alias exists.
  """
  @spec normalize_legacy_tool_name(String.t()) :: String.t()
  def normalize_legacy_tool_name(name) do
    Map.get(@legacy_tool_name_aliases, name, name)
  end

  @doc """
  Returns all legacy names that map to `canonical_name`.
  """
  @spec get_legacy_tool_names(String.t()) :: [String.t()]
  def get_legacy_tool_names(canonical_name) do
    @legacy_tool_name_aliases
    |> Enum.filter(fn {_legacy, canonical} -> canonical == canonical_name end)
    |> Enum.map(fn {legacy, _} -> legacy end)
  end

  # ── Content escaping ──────────────────────────────────────────────────────

  @doc """
  Escapes special characters in rule content for safe storage.

  Escaping order:
  1. Backslashes: `\\` → `\\\\`
  2. Opening paren: `(` → `\\(`
  3. Closing paren: `)` → `\\)`
  """
  @spec escape_rule_content(String.t()) :: String.t()
  def escape_rule_content(content) do
    content
    |> String.replace("\\", "\\\\")
    |> String.replace("(", "\\(")
    |> String.replace(")", "\\)")
  end

  @doc """
  Reverses the escaping applied by `escape_rule_content/1`.

  Unescaping order (reverse of escaping):
  1. Opening paren: `\\(` → `(`
  2. Closing paren: `\\)` → `)`
  3. Backslashes: `\\\\` → `\\`
  """
  @spec unescape_rule_content(String.t()) :: String.t()
  def unescape_rule_content(content) do
    content
    |> String.replace("\\(", "(")
    |> String.replace("\\)", ")")
    |> String.replace("\\\\", "\\")
  end

  # ── Parsing ───────────────────────────────────────────────────────────────

  @doc """
  Parses a permission rule string into a `rule_value` map.

  Handles escaped parentheses inside the content portion.

  ## Examples

      iex> from_string("Bash")
      %{tool_name: "Bash", rule_content: nil}

      iex> from_string("Bash(npm install)")
      %{tool_name: "Bash", rule_content: "npm install"}

      iex> from_string("Bash(python -c \\"print\\\\(1\\\\)\\")")
      %{tool_name: "Bash", rule_content: "python -c \\"print(1)\\""}
  """
  @spec from_string(String.t()) :: rule_value()
  def from_string(rule_string) do
    open_idx = find_first_unescaped(rule_string, ?(, 0)

    if open_idx == -1 do
      %{tool_name: normalize_legacy_tool_name(rule_string), rule_content: nil}
    else
      close_idx = find_last_unescaped(rule_string, ?))

      cond do
        close_idx == -1 or close_idx <= open_idx ->
          # Malformed — treat whole string as tool name
          %{tool_name: normalize_legacy_tool_name(rule_string), rule_content: nil}

        close_idx != byte_size(rule_string) - 1 ->
          # Content after closing paren — malformed
          %{tool_name: normalize_legacy_tool_name(rule_string), rule_content: nil}

        true ->
          tool_name = String.slice(rule_string, 0, open_idx)
          raw_content = String.slice(rule_string, open_idx + 1, close_idx - open_idx - 1)

          cond do
            tool_name == "" ->
              # "(foo)" form — malformed
              %{tool_name: normalize_legacy_tool_name(rule_string), rule_content: nil}

            raw_content == "" or raw_content == "*" ->
              # "Bash()" or "Bash(*)" — treat as tool-wide rule
              %{tool_name: normalize_legacy_tool_name(tool_name), rule_content: nil}

            true ->
              rule_content = unescape_rule_content(raw_content)
              %{tool_name: normalize_legacy_tool_name(tool_name), rule_content: rule_content}
          end
      end
    end
  end

  @doc """
  Converts a `rule_value` map back to its canonical string representation.

  ## Examples

      iex> to_string(%{tool_name: "Bash", rule_content: nil})
      "Bash"

      iex> to_string(%{tool_name: "Bash", rule_content: "npm install"})
      "Bash(npm install)"
  """
  @spec to_string(rule_value()) :: String.t()
  def to_string(%{tool_name: tool_name, rule_content: nil}) do
    tool_name
  end

  def to_string(%{tool_name: tool_name, rule_content: content}) do
    escaped = escape_rule_content(content)
    "#{tool_name}(#{escaped})"
  end

  # ── Private helpers ───────────────────────────────────────────────────────

  # Find the index of the first unescaped occurrence of `char` (codepoint)
  # starting at `pos`. A character is escaped when preceded by an odd number
  # of backslashes.
  @spec find_first_unescaped(String.t(), char(), non_neg_integer()) :: integer()
  defp find_first_unescaped(str, char, pos) do
    graphemes = String.graphemes(str)
    len = length(graphemes)

    Enum.reduce_while(pos..(len - 1)//1, -1, fn i, _acc ->
      ch = Enum.at(graphemes, i)

      if :binary.first(ch) == char do
        backslash_count = count_preceding_backslashes(graphemes, i)

        if rem(backslash_count, 2) == 0 do
          {:halt, i}
        else
          {:cont, -1}
        end
      else
        {:cont, -1}
      end
    end)
  end

  # Find the index of the last unescaped occurrence of `char`.
  @spec find_last_unescaped(String.t(), char()) :: integer()
  defp find_last_unescaped(str, char) do
    graphemes = String.graphemes(str)
    len = length(graphemes)

    Enum.reduce_while((len - 1)..0//-1, -1, fn i, _acc ->
      ch = Enum.at(graphemes, i)

      if :binary.first(ch) == char do
        backslash_count = count_preceding_backslashes(graphemes, i)

        if rem(backslash_count, 2) == 0 do
          {:halt, i}
        else
          {:cont, -1}
        end
      else
        {:cont, -1}
      end
    end)
  end

  @spec count_preceding_backslashes(list(String.t()), non_neg_integer()) :: non_neg_integer()
  defp count_preceding_backslashes(graphemes, index) do
    Enum.reduce_while((index - 1)..0//-1, 0, fn j, acc ->
      if Enum.at(graphemes, j) == "\\" do
        {:cont, acc + 1}
      else
        {:halt, acc}
      end
    end)
  end
end
