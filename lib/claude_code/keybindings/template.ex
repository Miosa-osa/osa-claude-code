defmodule ClaudeCode.Keybindings.Template do
  @moduledoc """
  Keybindings template file generator.

  Ported from: src/keybindings/template.ts

  Generates a well-documented template file content for
  `~/.claude/keybindings.json` based on the current default bindings.

  Reserved shortcuts that cannot be rebound are excluded so that the
  generated file does not immediately trigger `/doctor` warnings.
  """

  alias ClaudeCode.Keybindings.DefaultBindings
  alias ClaudeCode.Keybindings.ReservedShortcuts
  alias ClaudeCode.Keybindings.Types

  # ── Public API ─────────────────────────────────────────────────────────────

  @doc """
  Generate a template keybindings.json file content.

  Creates a fully valid JSON string with all default bindings (minus reserved
  shortcuts) that users can customize.  The output ends with a trailing
  newline.

  Mirrors `generateKeybindingsTemplate` in `src/keybindings/template.ts`.
  """
  @spec generate_keybindings_template(keyword()) :: String.t()
  def generate_keybindings_template(opts \\ []) do
    bindings = filter_reserved_shortcuts(DefaultBindings.default_bindings(opts))

    config = %{
      "$schema" => "https://www.schemastore.org/claude-code-keybindings.json",
      "$docs" => "https://code.claude.com/docs/en/keybindings",
      "bindings" => Enum.map(bindings, &block_to_json_map/1)
    }

    Jason.encode!(config, pretty: true) <> "\n"
  end

  # ── Private ────────────────────────────────────────────────────────────────

  # Filter out non-rebindable shortcuts so the generated template is valid.
  defp filter_reserved_shortcuts(blocks) do
    reserved_keys =
      ReservedShortcuts.non_rebindable()
      |> Enum.map(fn r -> ReservedShortcuts.normalize_key_for_comparison(r.key) end)
      |> MapSet.new()

    blocks
    |> Enum.map(fn block ->
      filtered_bindings =
        Enum.reject(block.bindings, fn {key, _action} ->
          MapSet.member?(reserved_keys, ReservedShortcuts.normalize_key_for_comparison(key))
        end)
        |> Enum.into(%{})

      %{block | bindings: filtered_bindings}
    end)
    |> Enum.reject(fn block -> map_size(block.bindings) == 0 end)
  end

  # Convert a keybinding block (which uses atom keys) to a string-keyed map
  # suitable for JSON encoding.
  defp block_to_json_map(%{context: ctx, bindings: bindings}) do
    %{"context" => ctx, "bindings" => bindings}
  end

  defp block_to_json_map(block) when is_map(block) do
    context = Map.get(block, :context) || Map.get(block, "context")
    bindings = Map.get(block, :bindings) || Map.get(block, "bindings") || %{}
    %{"context" => context, "bindings" => bindings}
  end
end
