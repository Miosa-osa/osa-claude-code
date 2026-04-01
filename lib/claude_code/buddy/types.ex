defmodule ClaudeCode.Buddy.Types do
  @moduledoc """
  Type definitions for the companion (buddy) system.

  Ported from: src/buddy/types.ts

  Defines rarities, species, eyes, hats, stats, and the `Companion` /
  `StoredCompanion` structs used throughout the buddy subsystem.
  """

  # ── Rarities ───────────────────────────────────────────────────────────────

  @rarities [:common, :uncommon, :rare, :epic, :legendary]

  @typedoc "Companion rarity tier."
  @type rarity :: :common | :uncommon | :rare | :epic | :legendary

  @doc "Ordered list of all rarity tiers."
  @spec rarities() :: [rarity()]
  def rarities, do: @rarities

  @rarity_weights %{common: 60, uncommon: 25, rare: 10, epic: 4, legendary: 1}

  @doc "Roll-weight map for rarities (sum = 100)."
  @spec rarity_weights() :: %{rarity() => pos_integer()}
  def rarity_weights, do: @rarity_weights

  @rarity_stars %{common: "★", uncommon: "★★", rare: "★★★", epic: "★★★★", legendary: "★★★★★"}

  @doc "Display star string for each rarity."
  @spec rarity_stars() :: %{rarity() => String.t()}
  def rarity_stars, do: @rarity_stars

  # ── Species ────────────────────────────────────────────────────────────────

  # Species names are stored as plain strings.
  @species ~w(duck goose blob cat dragon octopus owl penguin turtle snail ghost
              axolotl capybara cactus robot rabbit mushroom chonk)

  @typedoc "Companion species name."
  @type species :: String.t()

  @doc "All valid species names."
  @spec species() :: [species()]
  def species, do: @species

  # ── Eyes ───────────────────────────────────────────────────────────────────

  @eyes ["·", "✦", "×", "◉", "@", "°"]

  @typedoc "Eye character for a companion sprite."
  @type eye :: String.t()

  @doc "All valid eye characters."
  @spec eyes() :: [eye()]
  def eyes, do: @eyes

  # ── Hats ───────────────────────────────────────────────────────────────────

  @hats ~w(none crown tophat propeller halo wizard beanie tinyduck)

  @typedoc "Hat type for a companion sprite."
  @type hat :: String.t()

  @doc "All valid hat types."
  @spec hats() :: [hat()]
  def hats, do: @hats

  # ── Stats ──────────────────────────────────────────────────────────────────

  @stat_names ~w(DEBUGGING PATIENCE CHAOS WISDOM SNARK)

  @typedoc "Stat name for a companion."
  @type stat_name :: String.t()

  @doc "All stat names."
  @spec stat_names() :: [stat_name()]
  def stat_names, do: @stat_names

  # ── Companion types ────────────────────────────────────────────────────────

  @typedoc "Deterministic companion attributes derived from hash(userId)."
  @type companion_bones :: %{
          rarity: rarity(),
          species: species(),
          eye: eye(),
          hat: hat(),
          shiny: boolean(),
          stats: %{stat_name() => integer()}
        }

  @typedoc "Model-generated companion soul — stored in config after first hatch."
  @type companion_soul :: %{
          name: String.t(),
          personality: String.t()
        }

  @typedoc "Full companion: bones + soul + hatched timestamp."
  @type companion :: companion_bones() | companion_soul() | %{hatched_at: integer()}

  @typedoc "Persisted companion (soul + hatched_at). Bones are re-derived from userId."
  @type stored_companion :: companion_soul() | %{hatched_at: integer()}
end
