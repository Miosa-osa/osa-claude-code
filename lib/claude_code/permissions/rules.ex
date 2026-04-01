defmodule ClaudeCode.Permissions.Rules do
  @moduledoc """
  Permission rule struct and matching logic.

  Ported from:
    src/utils/permissions/PermissionRule.ts
    src/utils/permissions/permissionRuleParser.ts
    src/utils/permissions/shellRuleMatching.ts

  ## Rule format

  Rules are stored as `%Rule{}` structs. The `pattern` field holds the optional
  content portion of the original rule string — e.g. for `"Bash(git:*)"` the
  tool is `"Bash"` and the pattern is `"git:*"`.

  Rules without a pattern apply to the entire tool (tool-wide rules).

  ## Pattern types

  Three pattern syntaxes are supported, checked in priority order:

    1. **Prefix** — legacy `command:*` syntax. Matches any string starting with
       `command` followed by space or end-of-string.
       Example: `"git:*"` matches `"git status"`, `"git commit -m …"`, `"git"`.

    2. **Wildcard** — `*` glob within the pattern. `*` matches any sequence of
       characters (including spaces).  Use `\\*` for a literal asterisk.
       Example: `"npm run *"` matches `"npm run build"`, `"npm run test:watch"`.

    3. **Exact** — literal string comparison (case-sensitive, trimmed).

  ## Rule sources

  Rules can originate from several sources:

    - `:user_settings`    — `~/.claude/settings.json`
    - `:project_settings` — `<project>/.claude/settings.json`
    - `:local_settings`   — `<project>/.claude/settings.local.json`
    - `:policy_settings`  — enterprise managed policy settings
    - `:flag_settings`    — feature-flag driven settings
    - `:cli_arg`          — `--allowedTools` / `--disallowedTools` CLI flags
    - `:command`          — `/allow` slash command during session
    - `:session`          — runtime-granted (e.g. from permission prompt)
  """

  # ── Structs ─────────────────────────────────────────────────────────────

  @type behavior :: :allow | :deny | :ask

  @type source ::
          :user_settings
          | :project_settings
          | :local_settings
          | :policy_settings
          | :flag_settings
          | :cli_arg
          | :command
          | :session

  @type t :: %__MODULE__{
          tool: String.t(),
          pattern: String.t() | nil,
          behavior: behavior(),
          source: source()
        }

  defstruct [:tool, :pattern, :behavior, :source]

  # ── Default safe rules ───────────────────────────────────────────────────

  @doc """
  Returns the built-in default rules applied to every session.

  These mirror the read-only operations that Claude Code treats as auto-allowed
  when no conflicting deny rule is present.
  """
  @spec default_rules() :: [t()]
  def default_rules do
    [
      # Read-only file operations are always safe
      %__MODULE__{tool: "Read", pattern: nil, behavior: :allow, source: :session},
      %__MODULE__{tool: "Glob", pattern: nil, behavior: :allow, source: :session},
      %__MODULE__{tool: "Grep", pattern: nil, behavior: :allow, source: :session},
      %__MODULE__{tool: "LS", pattern: nil, behavior: :allow, source: :session},

      # Safe read-only Bash commands
      %__MODULE__{tool: "Bash", pattern: "git status", behavior: :allow, source: :session},
      %__MODULE__{tool: "Bash", pattern: "git log:*", behavior: :allow, source: :session},
      %__MODULE__{tool: "Bash", pattern: "git diff:*", behavior: :allow, source: :session},
      %__MODULE__{tool: "Bash", pattern: "cat:*", behavior: :allow, source: :session},
      %__MODULE__{tool: "Bash", pattern: "ls:*", behavior: :allow, source: :session},
      %__MODULE__{tool: "Bash", pattern: "echo:*", behavior: :allow, source: :session},
      %__MODULE__{tool: "Bash", pattern: "pwd", behavior: :allow, source: :session},
      %__MODULE__{tool: "Bash", pattern: "find:*", behavior: :allow, source: :session}
    ]
  end

  # ── Parsing ──────────────────────────────────────────────────────────────

  @doc """
  Parses a rule string like `"Bash(git:*)"` into a `%Rule{}`.

  Format: `"ToolName"` or `"ToolName(content)"`.
  Content may contain escaped parentheses (`\\(` and `\\)`).

  Returns `{:ok, rule}` or `{:error, reason}`.

  ## Examples

      iex> ClaudeCode.Permissions.Rules.parse("Bash", :allow, :session)
      {:ok, %ClaudeCode.Permissions.Rules{tool: "Bash", pattern: nil, behavior: :allow, source: :session}}

      iex> ClaudeCode.Permissions.Rules.parse("Bash(git:*)", :allow, :project_settings)
      {:ok, %ClaudeCode.Permissions.Rules{tool: "Bash", pattern: "git:*", behavior: :allow, source: :project_settings}}

      iex> ClaudeCode.Permissions.Rules.parse("Bash(npm install)", :allow, :session)
      {:ok, %ClaudeCode.Permissions.Rules{tool: "Bash", pattern: "npm install", behavior: :allow, source: :session}}
  """
  @spec parse(String.t(), behavior(), source()) :: {:ok, t()}
  def parse(rule_string, behavior, source)
      when behavior in [:allow, :deny, :ask] do
    {:ok, tool, pattern} = parse_rule_string(rule_string)

    {:ok,
     %__MODULE__{
       tool: normalize_tool_name(tool),
       pattern: pattern,
       behavior: behavior,
       source: source
     }}
  end

  @doc """
  Converts a `%Rule{}` back to its canonical string representation.

  ## Examples

      iex> rule = %ClaudeCode.Permissions.Rules{tool: "Bash", pattern: "git:*", behavior: :allow, source: :session}
      iex> ClaudeCode.Permissions.Rules.to_string(rule)
      "Bash(git:*)"
  """
  @spec to_string(t()) :: String.t()
  def to_string(%__MODULE__{tool: tool, pattern: nil}), do: tool
  def to_string(%__MODULE__{tool: tool, pattern: ""}), do: tool
  def to_string(%__MODULE__{tool: tool, pattern: pattern}) do
    "#{tool}(#{escape_rule_content(pattern)})"
  end

  # ── Matching ─────────────────────────────────────────────────────────────

  @doc """
  Returns `true` if `rule` matches the given `tool_name` and `input`.

  `input` is the content to match against the rule pattern — for Bash this is
  the command string; for Write/Edit it is the file path.

  Matching logic:

    1. The tool name must match exactly (case-sensitive).
    2. If the rule has no pattern, it matches the entire tool.
    3. Otherwise the input is matched against the pattern using the
       prefix → wildcard → exact precedence chain.
  """
  @spec matches?(t(), String.t(), String.t() | nil) :: boolean()
  def matches?(%__MODULE__{tool: rule_tool, pattern: nil}, tool_name, _input) do
    rule_tool == tool_name
  end

  def matches?(%__MODULE__{tool: rule_tool, pattern: pattern}, tool_name, input)
      when is_binary(input) do
    rule_tool == tool_name and match_pattern(pattern, input)
  end

  def matches?(%__MODULE__{pattern: pattern}, _tool_name, nil) when not is_nil(pattern) do
    # Pattern rule requires input; nil input cannot satisfy a pattern rule
    false
  end

  @doc """
  Returns `true` if the rule is a tool-wide rule (no pattern).
  """
  @spec tool_wide?(t()) :: boolean()
  def tool_wide?(%__MODULE__{pattern: nil}), do: true
  def tool_wide?(%__MODULE__{}), do: false

  # ── Pattern matching internals ────────────────────────────────────────────

  @doc false
  @spec match_pattern(String.t(), String.t()) :: boolean()
  def match_pattern(pattern, input) do
    cond do
      # 1. Legacy prefix syntax: "git:*" matches "git status", "git", "git commit …"
      prefix = extract_prefix(pattern) ->
        match_prefix(prefix, input)

      # 2. Wildcard syntax: contains unescaped `*` OR escaped `\*` (literal star).
      # Both cases must go through the wildcard engine because the engine handles
      # \* → regex-literal-asterisk and * → .* . A pattern with only \* has no
      # unescaped wildcards but still needs special handling to match literal *.
      has_wildcards?(pattern) or has_escaped_star?(pattern) ->
        match_wildcard(pattern, input)

      # 3. Exact match (trimmed)
      true ->
        String.trim(pattern) == String.trim(input)
    end
  end

  # Extracts the prefix from legacy `command:*` syntax.
  # Returns nil when the pattern is not legacy prefix syntax.
  defp extract_prefix(pattern) do
    case Regex.run(~r/^(.+):\*$/, pattern) do
      [_, prefix] -> prefix
      nil -> nil
    end
  end

  # Matches "git:*" style: input must equal prefix or start with "prefix "
  defp match_prefix(prefix, input) do
    input == prefix or String.starts_with?(input, prefix <> " ")
  end

  # Returns true when `pattern` contains at least one `\*` (escaped asterisk),
  # meaning the pattern wants to match a literal `*` character.
  defp has_escaped_star?(pattern) do
    String.contains?(pattern, "\\*")
  end

  # Returns true when `pattern` contains an unescaped `*` that is not part of `:*` at the end.
  defp has_wildcards?(pattern) do
    # Strip the trailing :* case (already handled as prefix)
    pat = if String.ends_with?(pattern, ":*"), do: String.slice(pattern, 0..-3//1), else: pattern

    pat
    |> String.graphemes()
    |> Enum.with_index()
    |> Enum.any?(fn {char, idx} ->
      char == "*" and not escaped_at?(pat, idx)
    end)
  end

  defp escaped_at?(str, idx) do
    count_preceding_backslashes(str, idx - 1, 0) |> rem(2) == 1
  end

  defp count_preceding_backslashes(_str, idx, count) when idx < 0, do: count

  defp count_preceding_backslashes(str, idx, count) do
    if String.at(str, idx) == "\\" do
      count_preceding_backslashes(str, idx - 1, count + 1)
    else
      count
    end
  end

  # Converts a wildcard pattern to a regex and tests it against the input.
  # Handles:
  #   - \* → literal asterisk (escaped in pattern)
  #   - \\  → literal backslash (escaped in pattern)
  #   - *   → .* (any sequence including spaces)
  # Special case: trailing " *" (single wildcard) makes trailing arg optional,
  # matching TS behaviour so "git *" matches bare "git".
  defp match_wildcard(pattern, input) do
    # Sentinel placeholders survive Regex.escape without being mistaken for
    # real wildcards or backslash sequences.
    escaped_star = "\x00ES\x00"
    escaped_bs = "\x00EB\x00"

    # Step 1: hide \* and \\ escape sequences behind sentinels.
    # Process left-to-right to handle \\ correctly before \*.
    processed =
      pattern
      |> String.replace("\\\\", escaped_bs)
      |> String.replace("\\*", escaped_star)

    # Count unescaped (real) wildcards in the placeholder-substituted string.
    star_count = processed |> String.graphemes() |> Enum.count(&(&1 == "*"))

    # Step 2: build regex body.
    # - Regex.escape escapes every regex metacharacter in `processed`, including
    #   any remaining literal `*` chars — but we want those to be wildcards.
    #   So we replace them BEFORE calling Regex.escape, using a sentinel.
    wildcard_ph = "\x00WC\x00"

    pre_escaped = String.replace(processed, "*", wildcard_ph)
    re_escaped = Regex.escape(pre_escaped)

    regex_body =
      re_escaped
      # Real wildcards → .*
      |> String.replace(wildcard_ph, ".*")
      # Restore escaped-backslash sentinel → literal \\ in regex
      |> String.replace(escaped_bs, "\\\\")
      # Restore escaped-star sentinel → literal \* in regex (matches literal *)
      |> String.replace(escaped_star, "\\*")

    # Make trailing " .*" optional when it's the only wildcard, so
    # "git *" matches bare "git" (mirrors TS wildcard matching behaviour).
    # Regex.escape turns spaces into "\\ " (backslash + space), so check for
    # both the plain " .*" and the escaped "\\ .*" variants and strip them with
    # String.replace_suffix (avoids off-by-one in slice arithmetic).
    regex_body =
      cond do
        star_count == 1 and String.ends_with?(regex_body, "\\ .*") ->
          String.replace_suffix(regex_body, "\\ .*", "( .*)?")

        star_count == 1 and String.ends_with?(regex_body, " .*") ->
          String.replace_suffix(regex_body, " .*", "( .*)?")

        true ->
          regex_body
      end

    case Regex.compile("^#{regex_body}$", "s") do
      {:ok, re} -> Regex.match?(re, input)
      {:error, _} -> false
    end
  end

  # ── Parsing internals ─────────────────────────────────────────────────────

  # Parses "ToolName" or "ToolName(content)" into {tool_name, pattern | nil}.
  # Handles escaped parens \( and \) inside content.
  defp parse_rule_string(rule_string) do
    case find_first_unescaped(rule_string, "(") do
      nil ->
        # No parenthesis — tool-wide rule
        {:ok, rule_string, nil}

      open_idx ->
        case find_last_unescaped(rule_string, ")") do
          nil ->
            {:ok, rule_string, nil}

          close_idx when close_idx <= open_idx ->
            {:ok, rule_string, nil}

          close_idx when close_idx != byte_size(rule_string) - 1 ->
            # Content after closing paren — treat as tool name
            {:ok, rule_string, nil}

          close_idx ->
            tool_name = String.slice(rule_string, 0, open_idx)
            raw_content = String.slice(rule_string, open_idx + 1, close_idx - open_idx - 1)

            cond do
              tool_name == "" ->
                {:ok, rule_string, nil}

              raw_content in ["", "*"] ->
                {:ok, tool_name, nil}

              true ->
                {:ok, tool_name, unescape_rule_content(raw_content)}
            end
        end
    end
  end

  # Find the index of the first unescaped occurrence of `char` in `str`.
  defp find_first_unescaped(str, char) do
    graphemes = String.graphemes(str)

    graphemes
    |> Enum.with_index()
    |> Enum.find(fn {c, idx} ->
      c == char and not escaped_at?(str, idx)
    end)
    |> case do
      {_, idx} -> idx
      nil -> nil
    end
  end

  # Find the index of the last unescaped occurrence of `char` in `str`.
  defp find_last_unescaped(str, char) do
    graphemes = String.graphemes(str)

    graphemes
    |> Enum.with_index()
    |> Enum.filter(fn {c, idx} ->
      c == char and not escaped_at?(str, idx)
    end)
    |> List.last()
    |> case do
      {_, idx} -> idx
      nil -> nil
    end
  end

  @doc false
  @spec escape_rule_content(String.t()) :: String.t()
  def escape_rule_content(content) do
    content
    |> String.replace("\\", "\\\\")
    |> String.replace("(", "\\(")
    |> String.replace(")", "\\)")
  end

  @doc false
  @spec unescape_rule_content(String.t()) :: String.t()
  def unescape_rule_content(content) do
    content
    |> String.replace("\\(", "(")
    |> String.replace("\\)", ")")
    |> String.replace("\\\\", "\\")
  end

  # ── Tool name normalisation ──────────────────────────────────────────────

  # Maps legacy tool names to their current canonical names.
  # Mirrors LEGACY_TOOL_NAME_ALIASES in permissionRuleParser.ts.
  @legacy_aliases %{
    "Task" => "Agent",
    "KillShell" => "TaskStop",
    "AgentOutputTool" => "TaskOutput",
    "BashOutputTool" => "TaskOutput"
  }

  @doc false
  @spec normalize_tool_name(String.t()) :: String.t()
  def normalize_tool_name(name), do: Map.get(@legacy_aliases, name, name)
end
