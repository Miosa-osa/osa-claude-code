defmodule ClaudeCode.Utils.Permissions.ShellRuleMatching do
  @moduledoc """
  Shared permission rule matching utilities for shell tools.

  Ported from: src/utils/permissions/shellRuleMatching.ts

  Extracts common logic for:
  - Parsing permission rules (exact, prefix, wildcard)
  - Matching commands against rules
  - Generating permission-update suggestions

  ## Rule formats

  | Format        | Example            | Meaning                           |
  |---------------|--------------------|-----------------------------------|
  | Exact         | `npm install`      | Command must match exactly        |
  | Prefix (legacy) | `npm:*`          | Command must start with `npm`     |
  | Wildcard      | `npm * install`    | `*` matches any character sequence |

  ### Wildcard semantics

  - `*` matches any sequence of characters (like `.*` in a regex)
  - `\\*` matches a literal asterisk
  - `\\\\` matches a literal backslash
  - A trailing ` *` (single wildcard) is made optional so `git *` matches
    both `git add` and bare `git`
  """

  @type shell_permission_rule ::
          {:exact, command :: String.t()}
          | {:prefix, prefix :: String.t()}
          | {:wildcard, pattern :: String.t()}

  # Null-byte sentinel placeholders — avoids recompiling regexes per call.
  @escaped_star_placeholder "\x00ESCAPED_STAR\x00"
  @escaped_backslash_placeholder "\x00ESCAPED_BACKSLASH\x00"

  # ── Rule parsing ──────────────────────────────────────────────────────────

  @doc """
  Returns the prefix from a legacy `:*` rule (e.g. `"npm:*"` → `"npm"`).
  Returns `nil` if the string does not match the legacy format.
  """
  @spec extract_prefix(String.t()) :: String.t() | nil
  def extract_prefix(rule) do
    case Regex.run(~r/^(.+):\*$/, rule) do
      [_, prefix] -> prefix
      _ -> nil
    end
  end

  @doc """
  Returns true if the pattern contains unescaped wildcards (not the legacy `:*` suffix).
  """
  @spec has_wildcards?(String.t()) :: boolean()
  def has_wildcards?(pattern) do
    if String.ends_with?(pattern, ":*") do
      false
    else
      graphemes = String.graphemes(pattern)
      len = length(graphemes)

      Enum.any?(0..(len - 1)//1, fn i ->
        ch = Enum.at(graphemes, i)

        if ch == "*" do
          backslash_count =
            Enum.reduce_while((i - 1)..0//-1, 0, fn j, acc ->
              if Enum.at(graphemes, j) == "\\" do
                {:cont, acc + 1}
              else
                {:halt, acc}
              end
            end)

          rem(backslash_count, 2) == 0
        else
          false
        end
      end)
    end
  end

  @doc """
  Parses a permission rule string into a `t:shell_permission_rule/0`.
  """
  @spec parse_permission_rule(String.t()) :: shell_permission_rule()
  def parse_permission_rule(rule) do
    cond do
      prefix = extract_prefix(rule) ->
        {:prefix, prefix}

      has_wildcards?(rule) ->
        {:wildcard, rule}

      true ->
        {:exact, rule}
    end
  end

  # ── Matching ──────────────────────────────────────────────────────────────

  @doc """
  Matches a command against a wildcard pattern.

  - `*` matches any character sequence (including empty).
  - `\\*` matches a literal `*`.
  - `\\\\` matches a literal `\\`.
  - A trailing ` *` with a single unescaped wildcard is made optional so
    `git *` matches both `git add` and bare `git`.
  - Matching is case-sensitive by default; pass `case_insensitive: true` to
    override.
  """
  @spec match_wildcard_pattern(String.t(), String.t(), keyword()) :: boolean()
  def match_wildcard_pattern(pattern, command, opts \\ []) do
    case_insensitive = Keyword.get(opts, :case_insensitive, false)
    trimmed = String.trim(pattern)

    # Process escape sequences to placeholders
    {processed, _} =
      trimmed
      |> String.graphemes()
      |> Enum.reduce({"", false}, fn char, {acc, escape_next} ->
        cond do
          escape_next ->
            replacement =
              case char do
                "*" -> @escaped_star_placeholder
                "\\" -> @escaped_backslash_placeholder
                _ -> "\\" <> char
              end

            {acc <> replacement, false}

          char == "\\" ->
            {acc, true}

          true ->
            {acc <> char, false}
        end
      end)

    # Escape regex metacharacters (except *)
    escaped =
      processed
      |> Regex.escape()
      |> String.replace("\\*", "*")

    # Convert unescaped * to .*
    with_wildcards = String.replace(escaped, "*", ".*")

    # Convert placeholders back to escaped literals
    regex_pattern =
      with_wildcards
      |> String.replace(@escaped_star_placeholder, "\\*")
      |> String.replace(@escaped_backslash_placeholder, "\\\\")

    # Count unescaped stars in `processed`
    unescaped_star_count =
      processed
      |> String.graphemes()
      |> Enum.count(&(&1 == "*"))

    # Make trailing " *" optional when it's the only wildcard
    final_pattern =
      if String.ends_with?(regex_pattern, " .*") and unescaped_star_count == 1 do
        String.slice(regex_pattern, 0, byte_size(regex_pattern) - 3) <> "( .*)?"
      else
        regex_pattern
      end

    flags = if case_insensitive, do: [:caseless, :dotall], else: [:dotall]

    case Regex.compile("^#{final_pattern}$", flags) do
      {:ok, regex} -> Regex.match?(regex, command)
      {:error, _} -> false
    end
  end

  # ── Suggestion helpers ────────────────────────────────────────────────────

  @doc "Builds an `add_rules` update for an exact command match."
  @spec suggestion_for_exact_command(String.t(), String.t()) :: [map()]
  def suggestion_for_exact_command(tool_name, command) do
    [
      {:add_rules, [%{tool_name: tool_name, rule_content: command}], :allow, :local_settings}
    ]
  end

  @doc "Builds an `add_rules` update for a prefix-style rule."
  @spec suggestion_for_prefix(String.t(), String.t()) :: [map()]
  def suggestion_for_prefix(tool_name, prefix) do
    [
      {:add_rules, [%{tool_name: tool_name, rule_content: "#{prefix}:*"}], :allow, :local_settings}
    ]
  end
end
