defmodule ClaudeCode.Keybindings.Validate do
  @moduledoc """
  Keybinding configuration validation.

  Ported from: src/keybindings/validate.ts

  Validates user keybinding config structure, detects duplicate bindings,
  checks for reserved shortcuts, and formats warnings for display.
  """

  alias ClaudeCode.Keybindings.Parser
  alias ClaudeCode.Keybindings.ReservedShortcuts
  alias ClaudeCode.Keybindings.Types

  # ── Types ──────────────────────────────────────────────────────────────────

  @typedoc "Category of validation issue."
  @type warning_type ::
          :parse_error
          | :duplicate
          | :reserved
          | :invalid_context
          | :invalid_action

  @typedoc """
  A warning or error about a keybinding configuration issue.
  """
  @type keybinding_warning :: %{
          type: warning_type(),
          severity: :error | :warning,
          message: String.t(),
          key: String.t() | nil,
          context: String.t() | nil,
          action: String.t() | nil,
          suggestion: String.t() | nil
        }

  @valid_contexts Types.keybinding_contexts()

  # ── Public API ─────────────────────────────────────────────────────────────

  @doc """
  Validate user keybinding config and return all warnings.

  `user_blocks` should be a list of maps with `"context"` and `"bindings"` keys,
  as parsed from the user's keybindings.json.

  Mirrors `validateUserConfig` in `src/keybindings/validate.ts`.
  """
  @spec validate_user_config(term()) :: [keybinding_warning()]
  def validate_user_config(user_blocks) when not is_list(user_blocks) do
    [
      %{
        type: :parse_error,
        severity: :error,
        message: "keybindings.json must contain an array",
        key: nil,
        context: nil,
        action: nil,
        suggestion: "Wrap your bindings in [ ]"
      }
    ]
  end

  def validate_user_config(user_blocks) do
    user_blocks
    |> Enum.with_index()
    |> Enum.flat_map(fn {block, i} -> validate_block(block, i) end)
  end

  @doc """
  Check for duplicate bindings within the same context.

  Only checks within a single context — duplicates across contexts are
  intentional (e.g., `"enter"` in Chat and `"enter"` in Confirmation).

  Mirrors `checkDuplicates` in `src/keybindings/validate.ts`.
  """
  @spec check_duplicates([Types.keybinding_block()]) :: [keybinding_warning()]
  def check_duplicates(blocks) do
    {warnings, _} =
      Enum.reduce(blocks, {[], %{}}, fn block, {warns, seen_by_ctx} ->
        ctx_map = Map.get(seen_by_ctx, block.context, %{})

        {block_warns, updated_ctx_map} =
          Enum.reduce(block.bindings, {[], ctx_map}, fn {key, action}, {w, cm} ->
            normalized = ReservedShortcuts.normalize_key_for_comparison(key)
            existing = Map.get(cm, normalized)

            new_warns =
              if existing && existing != action do
                [
                  %{
                    type: :duplicate,
                    severity: :warning,
                    message: "Duplicate binding \"#{key}\" in #{block.context} context",
                    key: key,
                    context: block.context,
                    action: action || "null (unbind)",
                    suggestion:
                      "Previously bound to \"#{existing}\". Only the last binding will be used."
                  }
                  | w
                ]
              else
                w
              end

            {new_warns, Map.put(cm, normalized, action || "null")}
          end)

        {warns ++ Enum.reverse(block_warns),
         Map.put(seen_by_ctx, block.context, updated_ctx_map)}
      end)

    warnings
  end

  @doc """
  Check for reserved shortcuts that may not work.

  Only checks user bindings (not default + user merged).

  Mirrors `checkReservedShortcuts` in `src/keybindings/validate.ts`.
  """
  @spec check_reserved_shortcuts([Types.parsed_binding()], String.t()) ::
          [keybinding_warning()]
  def check_reserved_shortcuts(bindings, platform \\ "linux") do
    reserved = ReservedShortcuts.get_reserved_shortcuts(platform)

    Enum.flat_map(bindings, fn binding ->
      key_display = Parser.chord_to_string(binding.chord)
      normalized = ReservedShortcuts.normalize_key_for_comparison(key_display)

      Enum.flat_map(reserved, fn res ->
        if ReservedShortcuts.normalize_key_for_comparison(res.key) == normalized do
          [
            %{
              type: :reserved,
              severity: res.severity,
              message: "\"#{key_display}\" may not work: #{res.reason}",
              key: key_display,
              context: binding.context,
              action: binding.action,
              suggestion: nil
            }
          ]
        else
          []
        end
      end)
    end)
  end

  @doc """
  Run all validations and return combined, deduplicated warnings.

  Mirrors `validateBindings` in `src/keybindings/validate.ts`.
  """
  @spec validate_bindings(term(), [Types.parsed_binding()], String.t()) ::
          [keybinding_warning()]
  def validate_bindings(user_blocks, _parsed_bindings, platform \\ "linux") do
    warnings = validate_user_config(user_blocks)

    extra_warnings =
      if is_list(user_blocks) and keybinding_block_array?(user_blocks) do
        duplicates = check_duplicates(user_blocks)
        user_bindings = get_user_bindings_for_validation(user_blocks)
        reserved = check_reserved_shortcuts(user_bindings, platform)
        duplicates ++ reserved
      else
        []
      end

    all_warnings = warnings ++ extra_warnings

    # Deduplicate (same key+context+type)
    {deduped, _seen} =
      Enum.reduce(all_warnings, {[], MapSet.new()}, fn w, {acc, seen} ->
        key = "#{w.type}:#{w.key}:#{w.context}"

        if MapSet.member?(seen, key) do
          {acc, seen}
        else
          {acc ++ [w], MapSet.put(seen, key)}
        end
      end)

    deduped
  end

  @doc """
  Detect duplicate keys within the same bindings block in a JSON string.

  JSON parsers silently use the last value for duplicate keys; this function
  checks the raw string to warn users about such duplicates.

  Only warns about duplicates within the same context's bindings object.

  Mirrors `checkDuplicateKeysInJson` in `src/keybindings/validate.ts`.
  """
  @spec check_duplicate_keys_in_json(String.t()) :: [keybinding_warning()]
  def check_duplicate_keys_in_json(json_string) do
    # Find each "bindings" block and check for duplicates within it
    # Pattern: "bindings" : { ... }
    bindings_pattern = ~r/"bindings"\s*:\s*\{([^{}]*(?:\{[^{}]*\}[^{}]*)*)\}/

    Regex.scan(bindings_pattern, json_string, return: :index)
    |> Enum.flat_map(fn [{match_start, _match_len}, {content_start, content_len}] ->
      block_content = String.slice(json_string, content_start, content_len)
      text_before = String.slice(json_string, 0, match_start)

      # Find context name by looking before the block
      context =
        case Regex.run(~r/"context"\s*:\s*"([^"]+)"[^{]*$/, text_before) do
          [_, ctx] -> ctx
          _ -> "unknown"
        end

      key_pattern = ~r/"([^"]+)"\s*:/
      keys = Regex.scan(key_pattern, block_content, capture: :all_but_first)

      {warnings, _} =
        Enum.reduce(keys, {[], %{}}, fn [key], {warns, counts} ->
          count = Map.get(counts, key, 0) + 1

          new_warns =
            if count == 2 do
              [
                %{
                  type: :duplicate,
                  severity: :warning,
                  message: "Duplicate key \"#{key}\" in #{context} bindings",
                  key: key,
                  context: context,
                  action: nil,
                  suggestion:
                    "This key appears multiple times in the same context. JSON uses the last value, earlier values are ignored."
                }
                | warns
              ]
            else
              warns
            end

          {new_warns, Map.put(counts, key, count)}
        end)

      Enum.reverse(warnings)
    end)
  end

  @doc """
  Format a single warning for display.

  Mirrors `formatWarning` in `src/keybindings/validate.ts`.
  """
  @spec format_warning(keybinding_warning()) :: String.t()
  def format_warning(warning) do
    icon = if warning.severity == :error, do: "✗", else: "⚠"
    severity_str = Atom.to_string(warning.severity)
    msg = "#{icon} Keybinding #{severity_str}: #{warning.message}"

    if warning.suggestion do
      msg <> "\n  #{warning.suggestion}"
    else
      msg
    end
  end

  @doc """
  Format multiple warnings for display.

  Mirrors `formatWarnings` in `src/keybindings/validate.ts`.
  """
  @spec format_warnings([keybinding_warning()]) :: String.t()
  def format_warnings([]), do: ""

  def format_warnings(warnings) do
    errors = Enum.filter(warnings, &(&1.severity == :error))
    warns = Enum.filter(warnings, &(&1.severity == :warning))

    lines = []

    lines =
      if length(errors) > 0 do
        error_label = plural(length(errors), "error")
        header = "Found #{length(errors)} keybinding #{error_label}:"
        formatted = Enum.map(errors, &format_warning/1)
        lines ++ [header | formatted]
      else
        lines
      end

    lines =
      if length(warns) > 0 do
        warn_label = plural(length(warns), "warning")
        header = "Found #{length(warns)} keybinding #{warn_label}:"
        formatted = Enum.map(warns, &format_warning/1)
        separator = if lines != [], do: [""], else: []
        lines ++ separator ++ [header | formatted]
      else
        lines
      end

    Enum.join(lines, "\n")
  end

  # ── Private ────────────────────────────────────────────────────────────────

  defp validate_block(block, index) when not is_map(block) do
    [
      %{
        type: :parse_error,
        severity: :error,
        message: "Keybinding block #{index + 1} is not an object",
        key: nil,
        context: nil,
        action: nil,
        suggestion: nil
      }
    ]
  end

  defp validate_block(block, index) do
    warnings = []
    context_name = Map.get(block, :context) || Map.get(block, "context")

    {warnings, context_name} =
      cond do
        is_nil(context_name) ->
          w = %{
            type: :parse_error,
            severity: :error,
            message: "Keybinding block #{index + 1} missing \"context\" field",
            key: nil,
            context: nil,
            action: nil,
            suggestion: nil
          }

          {[w | warnings], nil}

        context_name not in @valid_contexts ->
          w = %{
            type: :invalid_context,
            severity: :error,
            message: "Unknown context \"#{context_name}\"",
            key: nil,
            context: context_name,
            action: nil,
            suggestion: "Valid contexts: #{Enum.join(@valid_contexts, ", ")}"
          }

          {[w | warnings], nil}

        true ->
          {warnings, context_name}
      end

    raw_bindings = Map.get(block, :bindings) || Map.get(block, "bindings")

    if is_nil(raw_bindings) or not is_map(raw_bindings) do
      w = %{
        type: :parse_error,
        severity: :error,
        message: "Keybinding block #{index + 1} missing \"bindings\" field",
        key: nil,
        context: context_name,
        action: nil,
        suggestion: nil
      }

      Enum.reverse([w | warnings])
    else
      binding_warnings =
        Enum.flat_map(raw_bindings, fn {key, action} ->
          key_str = to_string(key)
          action_warns = validate_action(key_str, action, context_name)
          key_warns =
            case validate_keystroke(key_str) do
              nil -> []
              w -> [%{w | context: context_name}]
            end

          key_warns ++ action_warns
        end)

      Enum.reverse(warnings) ++ binding_warnings
    end
  end

  defp validate_keystroke(keystroke) do
    parts = keystroke |> String.downcase() |> String.split("+")

    empty_part = Enum.find(parts, fn p -> String.trim(p) == "" end)

    if empty_part do
      %{
        type: :parse_error,
        severity: :error,
        message: "Empty key part in \"#{keystroke}\"",
        key: keystroke,
        context: nil,
        action: nil,
        suggestion: "Remove extra \"+\" characters"
      }
    else
      parsed = Parser.parse_keystroke(keystroke)

      if parsed.key == "" and not parsed.ctrl and not parsed.alt and not parsed.shift and
           not parsed.meta do
        %{
          type: :parse_error,
          severity: :error,
          message: "Could not parse keystroke \"#{keystroke}\"",
          key: keystroke,
          context: nil,
          action: nil,
          suggestion: nil
        }
      else
        nil
      end
    end
  end

  defp validate_action(_key, action, _context) when not is_binary(action) and not is_nil(action) do
    []
  end

  defp validate_action(key, action, context) when is_binary(action) do
    if String.starts_with?(action, "command:") do
      format_warns =
        if Regex.match?(~r/^command:[a-zA-Z0-9:\-_]+$/, action) do
          []
        else
          [
            %{
              type: :invalid_action,
              severity: :warning,
              message:
                "Invalid command binding \"#{action}\" for \"#{key}\": command name may only contain alphanumeric characters, colons, hyphens, and underscores",
              key: key,
              context: context,
              action: action,
              suggestion: nil
            }
          ]
        end

      ctx_warns =
        if context && context != "Chat" do
          [
            %{
              type: :invalid_action,
              severity: :warning,
              message:
                "Command binding \"#{action}\" must be in \"Chat\" context, not \"#{context}\"",
              key: key,
              context: context,
              action: action,
              suggestion: "Move this binding to a block with \"context\": \"Chat\""
            }
          ]
        else
          []
        end

      format_warns ++ ctx_warns
    else
      if action == "voice:pushToTalk" do
        ks = Parser.parse_chord(key) |> List.first()

        if ks && not ks.ctrl && not ks.alt && not ks.shift && not ks.meta && not ks.super &&
             Regex.match?(~r/^[a-z]$/, ks.key) do
          [
            %{
              type: :invalid_action,
              severity: :warning,
              message:
                "Binding \"#{key}\" to voice:pushToTalk prints into the input during warmup; use space or a modifier combo like meta+k",
              key: key,
              context: context,
              action: action,
              suggestion: nil
            }
          ]
        else
          []
        end
      else
        []
      end
    end
  end

  defp validate_action(_key, _action, _context), do: []

  defp keybinding_block_array?(list) do
    Enum.all?(list, fn item ->
      is_map(item) and
        (Map.has_key?(item, :context) or Map.has_key?(item, "context")) and
        (Map.has_key?(item, :bindings) or Map.has_key?(item, "bindings"))
    end)
  end

  defp get_user_bindings_for_validation(user_blocks) do
    Enum.flat_map(user_blocks, fn block ->
      context = Map.get(block, :context) || Map.get(block, "context")
      raw_bindings = Map.get(block, :bindings) || Map.get(block, "bindings") || %{}

      Enum.map(raw_bindings, fn {key, action} ->
        key_str = to_string(key)
        chord = key_str |> String.split(" ") |> Enum.map(&Parser.parse_keystroke/1)
        %{chord: chord, action: action, context: context}
      end)
    end)
  end

  defp plural(1, word), do: word
  defp plural(_n, word), do: word <> "s"
end
