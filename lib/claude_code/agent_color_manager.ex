defmodule ClaudeCode.AgentColorManager do
  @moduledoc """
  Manages the palette of colours available for agent sessions.

  Ported from: `src/tools/AgentTool/agentColorManager.ts`

  The `/color` command uses this module to:

    1. Enumerate the list of valid colour names (`available_colors/0`)
    2. Validate a user-supplied name before persisting it (`valid_color?/1`)

  ## Available colours

  The palette mirrors the `AGENT_COLORS` constant from the TypeScript source.
  The names are lower-case strings that correspond to ANSI terminal colour
  names or hex palette entries used by the prompt bar renderer.
  """

  @agent_colors ~w(
    red
    green
    yellow
    blue
    magenta
    cyan
    orange
    pink
    purple
    teal
    coral
    lime
    indigo
    amber
    rose
  )

  # Build a MapSet once at compile time for O(1) lookups.
  @color_set MapSet.new(@agent_colors)

  # ── Public API ──────────────────────────────────────────────────────────────

  @doc """
  Return the list of all available colour name strings, in display order.

  These are the names accepted by `valid_color?/1` and by the `/color` command.
  The reset aliases (`default`, `reset`, `none`, `gray`, `grey`) are handled
  separately by the command layer and are not included here.
  """
  @spec available_colors() :: [String.t()]
  def available_colors, do: @agent_colors

  @doc """
  Return `true` if `color` is a recognised colour name.

  Comparison is case-sensitive; callers are responsible for normalising to
  lower case before calling this function (the `/color` command does
  `String.downcase/1` on the user input).

  ## Examples

      iex> ClaudeCode.AgentColorManager.valid_color?("red")
      true

      iex> ClaudeCode.AgentColorManager.valid_color?("chartreuse")
      false

      iex> ClaudeCode.AgentColorManager.valid_color?("Red")
      false
  """
  @spec valid_color?(String.t()) :: boolean()
  def valid_color?(color) when is_binary(color) do
    MapSet.member?(@color_set, color)
  end

  def valid_color?(_), do: false
end
