defmodule ClaudeCode.Utils.Bash.Prefix do
  @moduledoc """
  Command prefix computation for shell command analysis.

  Ported from `src/utils/bash/prefix.ts`.

  Provides utilities to determine the "prefix" of a shell command — the
  canonical minimal prefix used to identify the command for permission checks.
  For example, `git fetch origin main` has prefix `"git fetch"` and
  `sudo npm install` has prefix `"sudo npm install"` (unwrapping the `sudo`
  wrapper to reveal the inner command prefix).

  ## Key functions

  * `get_command_prefix_static/3` — parse a single command and return its
    prefix (recursing into wrapper commands)
  * `get_compound_command_prefixes_static/2` — split a compound command
    (`cmd1 && cmd2`) and compute a collapsed list of prefixes
  * `longest_common_prefix/1` — word-aligned LCP of a list of strings

  ## Wrapper commands

  Wrapper commands (e.g. `timeout`, `sudo`, `nice`) are handled by recursing
  into the wrapped command. `nice` is always treated as a wrapper regardless
  of its spec. Commands whose spec has an `isCommand: true` argument are also
  wrappers unless the first argument matches a known subcommand (to handle
  `git`-style specs that include `isCommand` args for aliases).
  """

  alias ClaudeCode.Utils.Bash.Commands
  alias ClaudeCode.Utils.Bash.Parser
  alias ClaudeCode.Utils.Bash.Registry

  # Wrapper commands with complex option handling
  @wrapper_commands MapSet.new(["nice"])

  # Regex patterns for prefix.ts
  @numeric_re ~r/^\d+$/
  @env_var_re ~r/^[A-Za-z_][A-Za-z0-9_]*=/

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc """
  Compute the command prefix for a single shell command.

  Returns `{:ok, %{command_prefix: prefix_or_nil}}` on success, or `{:ok, nil}`
  if the command cannot be analysed (depth / wrapper count exceeded).

  `recursion_depth` prevents infinite recursion in deeply nested wrappers.
  `wrapper_count` caps the number of wrapper layers that are unwrapped.
  """
  @spec get_command_prefix_static(String.t(), non_neg_integer(), non_neg_integer()) ::
          {:ok, %{command_prefix: String.t() | nil} | nil}
  def get_command_prefix_static(command, recursion_depth \\ 0, wrapper_count \\ 0) do
    if wrapper_count > 2 or recursion_depth > 10 do
      {:ok, nil}
    else
      case Parser.parse_command(command) do
        nil ->
          {:ok, nil}

        parsed ->
          if parsed.command_node == nil do
            {:ok, %{command_prefix: nil}}
          else
            build_prefix(parsed, recursion_depth, wrapper_count)
          end
      end
    end
  end

  @doc """
  Compute prefixes for a compound command (e.g. `cmd1 && cmd2 ; cmd3`).

  For a single command this is equivalent to `get_command_prefix_static/3`
  returning a single-element list. For compound commands, per-subcommand
  prefixes are computed and then collapsed by grouping on the root word and
  computing the word-aligned longest common prefix within each group.

  `exclude_subcommand` is an optional predicate. When it returns `true` for a
  subcommand string, that subcommand is skipped (used e.g. to skip read-only
  commands that are already auto-allowed).
  """
  @spec get_compound_command_prefixes_static(String.t(), (String.t() -> boolean()) | nil) ::
          [String.t()]
  def get_compound_command_prefixes_static(command, exclude_subcommand \\ nil) do
    subcommands = Commands.split_command_deprecated(command)

    if length(subcommands) <= 1 do
      case get_command_prefix_static(command) do
        {:ok, %{command_prefix: prefix}} when not is_nil(prefix) -> [prefix]
        _ -> []
      end
    else
      prefixes =
        subcommands
        |> Enum.flat_map(fn subcmd ->
          trimmed = String.trim(subcmd)

          if exclude_subcommand && exclude_subcommand.(trimmed) do
            []
          else
            case get_command_prefix_static(trimmed) do
              {:ok, %{command_prefix: prefix}} when not is_nil(prefix) -> [prefix]
              _ -> []
            end
          end
        end)

      if prefixes == [] do
        []
      else
        # Group by root word (first space-separated token)
        groups =
          Enum.reduce(prefixes, %{}, fn prefix, acc ->
            root = prefix |> String.split(" ") |> List.first() || prefix
            Map.update(acc, root, [prefix], fn existing -> [prefix | existing] end)
          end)

        Enum.map(groups, fn {_root, group} ->
          group |> Enum.reverse() |> longest_common_prefix()
        end)
      end
    end
  end

  @doc """
  Compute the word-aligned longest common prefix of a list of strings.

  Words are split on space. The result is joined with spaces. The result is
  always at least one word (the first word of the first string).

  ## Examples

      iex> longest_common_prefix(["git fetch", "git worktree"])
      "git"

      iex> longest_common_prefix(["npm run test", "npm run lint"])
      "npm run"

      iex> longest_common_prefix(["echo"])
      "echo"

  """
  @spec longest_common_prefix([String.t()]) :: String.t()
  def longest_common_prefix([]), do: ""
  def longest_common_prefix([single]), do: single

  def longest_common_prefix([first | rest]) do
    first_words = String.split(first, " ")
    num_words = length(first_words)

    common_count =
      Enum.reduce(rest, num_words, fn s, acc ->
        other_words = String.split(s, " ")
        count_shared_words(first_words, other_words, 0, acc)
      end)

    first_words
    |> Enum.take(max(1, common_count))
    |> Enum.join(" ")
  end

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  defp build_prefix(parsed, recursion_depth, wrapper_count) do
    cmd_args = Parser.extract_command_arguments(parsed.command_node)
    [cmd | args] = cmd_args

    if is_nil(cmd) do
      {:ok, %{command_prefix: nil}}
    else
      {:ok, spec} = Registry.get_command_spec(cmd)

      is_wrapper =
        MapSet.member?(@wrapper_commands, cmd) or
          (spec != nil and spec_has_is_command_arg?(spec))

      # If wrapper but first arg matches a known subcommand, treat as regular
      is_wrapper =
        if is_wrapper and length(args) > 0 and known_subcommand?(List.first(args), spec) do
          false
        else
          is_wrapper
        end

      prefix_result =
        if is_wrapper do
          handle_wrapper(cmd, args, spec, recursion_depth, wrapper_count)
        else
          build_spec_prefix(cmd, args, spec)
        end

      if prefix_result == nil and recursion_depth == 0 and is_wrapper do
        {:ok, nil}
      else
        env_vars = Map.get(parsed, :env_vars, [])
        env_prefix = if env_vars != [], do: Enum.join(env_vars, " ") <> " ", else: ""

        command_prefix = if prefix_result, do: env_prefix <> prefix_result, else: nil
        {:ok, %{command_prefix: command_prefix}}
      end
    end
  end

  defp spec_has_is_command_arg?(nil), do: false

  defp spec_has_is_command_arg?(spec) do
    case Map.get(spec, :args) do
      nil -> false
      args -> args |> List.wrap() |> Enum.any?(fn arg -> Map.get(arg, :is_command) == true end)
    end
  end

  defp known_subcommand?(_arg, nil), do: false
  defp known_subcommand?(_arg, spec) when not is_map_key(spec, :subcommands), do: false

  defp known_subcommand?(arg, %{subcommands: subs}) when is_list(subs) do
    Enum.any?(subs, fn sub ->
      case Map.get(sub, :name) do
        names when is_list(names) -> arg in names
        name when is_binary(name) -> arg == name
        _ -> false
      end
    end)
  end

  defp known_subcommand?(_arg, _spec), do: false

  # Build prefix using spec (non-wrapper command).
  # Delegates to the shell/spec_prefix logic if available; otherwise falls
  # back to returning just the command name.
  defp build_spec_prefix(cmd, args, spec) do
    case ClaudeCode.Utils.Shell.SpecPrefix.build_prefix(cmd, args, spec) do
      {:ok, result} -> result
      _ -> cmd
    end
  rescue
    # SpecPrefix may not be available yet; fall back gracefully
    _ -> cmd
  end

  defp handle_wrapper(command, args, spec, recursion_depth, wrapper_count) do
    # Try spec-guided approach: find the isCommand arg position
    command_arg_index =
      case Map.get(spec || %{}, :args) do
        nil ->
          -1

        spec_args ->
          spec_args
          |> List.wrap()
          |> Enum.find_index(fn arg -> Map.get(arg, :is_command) == true end)
          |> Kernel.||(-1)
      end

    if command_arg_index != -1 do
      handle_wrapper_at_index(command, args, command_arg_index, recursion_depth, wrapper_count)
    else
      # Fallback: find first non-flag, non-numeric, non-env-var arg
      wrapped =
        Enum.find(args, fn arg ->
          not String.starts_with?(arg, "-") and
            not Regex.match?(@numeric_re, arg) and
            not Regex.match?(@env_var_re, arg)
        end)

      if is_nil(wrapped) do
        command
      else
        wrapped_idx = Enum.find_index(args, fn a -> a == wrapped end)
        remaining = Enum.drop(args, wrapped_idx)

        case get_command_prefix_static(
               Enum.join(remaining, " "),
               recursion_depth + 1,
               wrapper_count + 1
             ) do
          {:ok, nil} -> nil
          {:ok, %{command_prefix: nil}} -> nil
          {:ok, %{command_prefix: inner}} -> "#{command} #{inner}"
        end
      end
    end
  end

  defp handle_wrapper_at_index(command, args, command_arg_index, recursion_depth, wrapper_count) do
    parts = [command]

    result =
      Enum.reduce_while(0..min(command_arg_index, length(args) - 1), {parts, :continue}, fn i,
                                                                                              {acc,
                                                                                               _} ->
        arg = Enum.at(args, i)

        if i == command_arg_index do
          remaining = Enum.drop(args, i) |> Enum.join(" ")

          case get_command_prefix_static(remaining, recursion_depth + 1, wrapper_count + 1) do
            {:ok, %{command_prefix: inner}} when not is_nil(inner) ->
              inner_words = String.split(inner, " ")
              {:halt, {acc ++ inner_words, :found}}

            _ ->
              {:halt, {acc, :not_found}}
          end
        else
          if arg && not String.starts_with?(arg, "-") and not Regex.match?(@env_var_re, arg) do
            {:cont, {acc ++ [arg], :continue}}
          else
            {:cont, {acc, :continue}}
          end
        end
      end)

    case result do
      {parts_list, :found} -> Enum.join(parts_list, " ")
      _ -> nil
    end
  end

  defp count_shared_words(_words1, _words2, idx, limit) when idx >= limit, do: limit

  defp count_shared_words(words1, words2, idx, limit) do
    w1 = Enum.at(words1, idx)
    w2 = Enum.at(words2, idx)

    if w1 == w2 and not is_nil(w1) do
      count_shared_words(words1, words2, idx + 1, limit)
    else
      idx
    end
  end
end
