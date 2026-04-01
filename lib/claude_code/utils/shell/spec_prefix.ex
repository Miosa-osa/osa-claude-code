defmodule ClaudeCode.Utils.Shell.SpecPrefix do
  @moduledoc """
  Fig-spec-driven command prefix extraction.

  Ported from `src/utils/shell/specPrefix.ts`.

  Given a command name, its argument list, and its `CommandSpec` (from
  `ClaudeCode.Utils.Bash.Registry`), walks the spec to find how deep into
  the arguments a meaningful prefix extends.

  ## Examples

  * `git -C /repo status --short` → `"git status"` (spec says `-C` takes a
    value, skip it; `status` is a known subcommand)
  * `npm run test` → `"npm run"` (depth 2)
  * `kubectl get pods` → `"kubectl get"` (DEPTH_RULES `kubectl: 3`)

  ## Depth rules

  Certain well-known tools have hard-coded depth overrides in `@depth_rules`
  to compensate for missing or incomplete specs. These take priority over spec
  introspection.

  Pure over `(command, args, spec)` — no parser dependency. Extracted from
  `bash/prefix.ex` so the PowerShell extractor can reuse it; external CLIs
  (git, npm, kubectl) are shell-agnostic.
  """

  alias ClaudeCode.Utils.Bash.Registry

  # URL protocols for file/URL detection
  @url_protocols ["http://", "https://", "ftp://"]

  # Hard-coded depth overrides for commands whose fig specs aren't available
  # at runtime (dynamic imports don't work in native builds). Without these,
  # `calculate_depth/3` falls back to 2, producing overly broad prefixes.
  @depth_rules %{
    "rg" => 2,
    "pre-commit" => 2,
    "gcloud" => 4,
    "gcloud compute" => 6,
    "gcloud beta" => 6,
    "aws" => 4,
    "az" => 4,
    "kubectl" => 3,
    "docker" => 3,
    "dotnet" => 3,
    "git push" => 2
  }

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc """
  Build the command prefix from a command name, argument list, and spec.

  Returns `{:ok, prefix_string}` or `{:error, reason}`.
  """
  @spec build_prefix(String.t(), [String.t()], Registry.command_spec() | nil) ::
          {:ok, String.t()} | {:error, String.t()}
  def build_prefix(command, args, spec) do
    max_depth = calculate_depth(command, args, spec)
    parts = [command]
    has_subcommands = spec != nil and Map.get(spec, :subcommands, []) != []

    {parts, _found_sub} =
      Enum.reduce_while(
        Enum.with_index(args),
        {parts, false},
        fn {arg, i}, {acc_parts, found_sub} ->
          if is_nil(arg) or length(acc_parts) >= max_depth do
            {:halt, {acc_parts, found_sub}}
          else
            cond do
              String.starts_with?(arg, "-") ->
                handle_flag(arg, i, args, spec, acc_parts, found_sub, has_subcommands,
                  command)

              should_stop_at_arg?(arg, Enum.take(args, i), spec) ->
                {:halt, {acc_parts, found_sub}}

              true ->
                new_found = has_subcommands and not found_sub and known_subcommand?(arg, spec)
                {:cont, {acc_parts ++ [arg], new_found}}
            end
          end
        end
      )

    {:ok, Enum.join(parts, " ")}
  end

  # ---------------------------------------------------------------------------
  # Private: flag handling
  # ---------------------------------------------------------------------------

  defp handle_flag(arg, i, args, spec, parts, found_sub, has_subcommands, command) do
    # Special case: python -c should stop after -c
    if arg == "-c" and String.downcase(command) in ["python", "python3"] do
      {:halt, {parts, found_sub}}
    else
      # Check for isCommand/isModule flags that should be included in prefix
      if spec_flag_has_command_arg?(arg, spec) do
        {:cont, {parts ++ [arg], found_sub}}
      else
        # For commands with subcommands, skip global flags to find the subcommand
        if has_subcommands and not found_sub do
          # Skip this flag and its argument if it takes one
          next_arg = Enum.at(args, i + 1)

          if flag_takes_arg?(arg, next_arg, spec) do
            # Skip both flag and value — we'll land on i+1 (value) and then
            # the loop continues from i+2 naturally via reduce
            {:cont, {parts, found_sub}}
          else
            {:cont, {parts, found_sub}}
          end
        else
          {:halt, {parts, found_sub}}
        end
      end
    end
  end

  defp spec_flag_has_command_arg?(flag, nil), do: false

  defp spec_flag_has_command_arg?(flag, spec) do
    case Map.get(spec, :options) do
      nil ->
        false

      options ->
        option = Enum.find(options, fn opt ->
          names = opt[:name] |> List.wrap()
          flag in names
        end)

        if option && Map.get(option, :args) do
          option[:args]
          |> List.wrap()
          |> Enum.any?(fn a -> Map.get(a, :is_command) or Map.get(a, :is_module) end)
        else
          false
        end
    end
  end

  # ---------------------------------------------------------------------------
  # Private: depth calculation
  # ---------------------------------------------------------------------------

  defp calculate_depth(command, args, spec) do
    first_sub = find_first_subcommand(args, spec)
    cmd_lower = String.downcase(command)

    key =
      if first_sub,
        do: "#{cmd_lower} #{String.downcase(first_sub)}",
        else: cmd_lower

    cond do
      Map.has_key?(@depth_rules, key) ->
        Map.get(@depth_rules, key)

      Map.has_key?(@depth_rules, cmd_lower) ->
        Map.get(@depth_rules, cmd_lower)

      spec == nil ->
        2

      true ->
        calculate_depth_from_spec(command, args, spec, first_sub)
    end
  end

  defp calculate_depth_from_spec(_command, args, spec, first_sub) do
    # Check for isCommand/isModule flags
    options = Map.get(spec, :options, []) || []
    has_flags = Enum.any?(args, fn a -> a && String.starts_with?(a, "-") end)

    if options != [] and has_flags do
      flag_has_cmd_arg =
        Enum.any?(args, fn arg ->
          if arg && String.starts_with?(arg, "-") do
            opt = Enum.find(options, fn o ->
              List.wrap(o[:name]) |> Enum.member?(arg)
            end)
            opt && opt[:args] &&
              List.wrap(opt[:args]) |> Enum.any?(fn a -> a[:is_command] or a[:is_module] end)
          else
            false
          end
        end)

      if flag_has_cmd_arg, do: return_depth(3)
    end

    # Subcommand depth
    if first_sub && length(Map.get(spec, :subcommands, []) || []) > 0 do
      sub_spec = find_subcommand_spec(first_sub, Map.get(spec, :subcommands, []))

      case sub_spec do
        nil ->
          2

        sub ->
          cond do
            sub[:args] &&
                List.wrap(sub[:args]) |> Enum.any?(fn a -> a[:is_command] end) ->
              3

            sub[:args] &&
                List.wrap(sub[:args]) |> Enum.any?(fn a -> a[:is_variadic] end) ->
              2

            length(Map.get(sub, :subcommands, []) || []) > 0 ->
              4

            sub[:args] == nil ->
              2

            true ->
              3
          end
      end
    else
      spec_args = Map.get(spec, :args)

      cond do
        spec_args == nil ->
          if Map.get(spec, :args) &&
               List.wrap(Map.get(spec, :args)) |> Enum.any?(fn a -> a[:is_dangerous] end),
             do: 3,
             else: 2

        List.wrap(spec_args) |> Enum.any?(fn a -> a[:is_command] end) ->
          if not is_list(spec_args) and spec_args[:is_command] do
            2
          else
            idx = Enum.find_index(List.wrap(spec_args), fn a -> a[:is_command] end)
            min(2 + idx, 3)
          end

        length(Map.get(spec, :subcommands, []) || []) == 0 ->
          cond do
            List.wrap(spec_args) |> Enum.any?(fn a -> a[:is_variadic] end) -> 1
            List.first(List.wrap(spec_args)) && not List.first(List.wrap(spec_args))[:is_optional] -> 2
            true -> 2
          end

        true ->
          if List.wrap(spec_args) |> Enum.any?(fn a -> a[:is_dangerous] end), do: 3, else: 2
      end
    end
  end

  defp return_depth(n), do: n

  # ---------------------------------------------------------------------------
  # Private: subcommand helpers
  # ---------------------------------------------------------------------------

  defp find_first_subcommand(args, spec) do
    Enum.reduce_while(Enum.with_index(args), nil, fn {arg, i}, _acc ->
      if is_nil(arg) do
        {:cont, nil}
      else
        if String.starts_with?(arg, "-") do
          next = Enum.at(args, i + 1)
          if flag_takes_arg?(arg, next, spec), do: {:cont, nil}, else: {:cont, nil}
        else
          if spec == nil or length(Map.get(spec, :subcommands, []) || []) == 0 do
            {:halt, arg}
          else
            if known_subcommand?(arg, spec), do: {:halt, arg}, else: {:cont, nil}
          end
        end
      end
    end)
  end

  defp known_subcommand?(_arg, nil), do: false

  defp known_subcommand?(arg, spec) do
    subs = Map.get(spec, :subcommands) || []
    arg_lower = String.downcase(arg)

    Enum.any?(subs, fn sub ->
      names = List.wrap(Map.get(sub, :name, ""))
      Enum.any?(names, fn n -> String.downcase(n) == arg_lower end)
    end)
  end

  defp find_subcommand_spec(_sub, []), do: nil

  defp find_subcommand_spec(sub, subs) do
    sub_lower = String.downcase(sub)

    Enum.find(subs, fn s ->
      names = List.wrap(Map.get(s, :name, ""))
      Enum.any?(names, fn n -> String.downcase(n) == sub_lower end)
    end)
  end

  defp flag_takes_arg?(_flag, nil, _spec), do: false

  defp flag_takes_arg?(flag, next_arg, spec) do
    # Check spec options
    has_arg_in_spec =
      case spec && Map.get(spec, :options) do
        nil ->
          false

        options ->
          opt = Enum.find(options, fn o -> List.wrap(o[:name]) |> Enum.member?(flag) end)
          opt != nil and Map.get(opt, :args) != nil
      end

    if has_arg_in_spec do
      true
    else
      # Heuristic: next arg isn't a flag and isn't a known subcommand
      subs = (spec && Map.get(spec, :subcommands)) || []
      next_arg && not String.starts_with?(next_arg, "-") and
        length(subs) > 0 and not known_subcommand?(next_arg, spec)
    end
  end

  # ---------------------------------------------------------------------------
  # Private: stop-at-arg detection
  # ---------------------------------------------------------------------------

  defp should_stop_at_arg?(arg, _prev_args, _spec) do
    if String.starts_with?(arg, "-"), do: return_stop(true)

    dot_idx = :binary.match(arg, ".") |> last_dot_index(arg)

    has_extension =
      dot_idx > 0 and dot_idx < String.length(arg) - 1 and
        not String.contains?(String.slice(arg, dot_idx + 1, String.length(arg)), ":")

    has_file = String.contains?(arg, "/") or has_extension
    has_url = Enum.any?(@url_protocols, fn proto -> String.starts_with?(arg, proto) end)

    has_file or has_url
  end

  defp return_stop(b), do: b

  defp last_dot_index(:nomatch, _str), do: -1

  defp last_dot_index(_, str) do
    graphemes = String.graphemes(str)

    graphemes
    |> Enum.with_index()
    |> Enum.filter(fn {c, _} -> c == "." end)
    |> List.last()
    |> case do
      nil -> -1
      {_, i} -> i
    end
  end
end
