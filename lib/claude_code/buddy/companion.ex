defmodule ClaudeCode.Buddy.Companion do
  @moduledoc """
  Companion roll and retrieval logic.

  Ported from: src/buddy/companion.ts

  Deterministically derives companion bones from `hash(userId + salt)` using
  a seeded PRNG (Mulberry32).  The result is cached in-process so the
  500 ms sprite-tick, per-keystroke prompt-input, and per-turn observer all
  hit cache hits after the first call.
  """

  alias ClaudeCode.Buddy.Types

  @salt "friend-2026-401"

  # ── Types ──────────────────────────────────────────────────────────────────

  @typedoc "Result of a companion roll."
  @type roll :: %{
          bones: Types.companion_bones(),
          inspiration_seed: non_neg_integer()
        }

  # ── ETS cache ─────────────────────────────────────────────────────────────

  # We use a simple process dictionary entry for caching within a request
  # context.  A GenServer cache or ETS can replace this for cross-process use.

  @doc """
  Roll companion bones from a user ID string.

  Results are cached in the process dictionary to match the in-process
  memoize behaviour of the TypeScript source.

  Mirrors `roll` in `src/buddy/companion.ts`.
  """
  @spec roll(String.t()) :: roll()
  def roll(user_id) do
    key = user_id <> @salt

    case Process.get({:companion_roll, key}) do
      nil ->
        result = roll_from(mulberry32(hash_string(key)))
        Process.put({:companion_roll, key}, result)
        result

      cached ->
        cached
    end
  end

  @doc """
  Roll with an explicit seed string (for testing / previewing).

  Mirrors `rollWithSeed`.
  """
  @spec roll_with_seed(String.t()) :: roll()
  def roll_with_seed(seed), do: roll_from(mulberry32(hash_string(seed)))

  @doc """
  Retrieve the full companion for the current user, merging stored soul with
  freshly-rolled bones.

  Returns `nil` when no companion is stored in config.

  Mirrors `getCompanion` in `src/buddy/companion.ts`.
  """
  @spec get_companion(map()) :: Types.companion() | nil
  def get_companion(config) do
    case Map.get(config, :companion) do
      nil -> nil
      stored -> merge_companion(stored, config)
    end
  end

  # ── Private ────────────────────────────────────────────────────────────────

  defp merge_companion(stored, config) do
    user_id = get_in(config, [:oauth_account, :account_uuid]) || Map.get(config, :user_id, "anon")
    %{bones: bones} = roll(user_id)
    Map.merge(stored, bones)
  end

  defp roll_from(rng) do
    {rarity, rng} = roll_rarity(rng)

    {species, rng} = pick(rng, Types.species())
    {eye, rng} = pick(rng, Types.eyes())

    hat_pool = if rarity == :common, do: ["none"], else: Types.hats()
    {hat, rng} = pick(rng, hat_pool)

    {shiny_val, rng} = next_float(rng)
    shiny = shiny_val < 0.01

    {stats, rng} = roll_stats(rng, rarity)

    {inspiration_seed_float, _rng} = next_float(rng)

    bones = %{
      rarity: rarity,
      species: species,
      eye: eye,
      hat: hat,
      shiny: shiny,
      stats: stats
    }

    %{bones: bones, inspiration_seed: floor(inspiration_seed_float * 1_000_000_000)}
  end

  defp roll_rarity(rng) do
    weights = Types.rarity_weights()
    total = Enum.sum(Map.values(weights))
    {f, rng} = next_float(rng)
    roll = f * total

    result =
      Enum.reduce_while(Types.rarities(), {roll, :common}, fn rarity, {remaining, _} ->
        w = weights[rarity]
        remaining = remaining - w
        if remaining < 0, do: {:halt, {remaining, rarity}}, else: {:cont, {remaining, rarity}}
      end)

    {elem(result, 1), rng}
  end

  @rarity_floor %{common: 5, uncommon: 15, rare: 25, epic: 35, legendary: 50}

  defp roll_stats(rng, rarity) do
    floor = @rarity_floor[rarity]
    stat_names = Types.stat_names()

    {peak, rng} = pick(rng, stat_names)

    {dump, rng} =
      Enum.reduce_while(Stream.cycle([nil]), {nil, rng}, fn _, {_, r} ->
        {candidate, r2} = pick(r, stat_names)
        if candidate != peak, do: {:halt, {candidate, r2}}, else: {:cont, {nil, r2}}
      end)

    {stats, rng} =
      Enum.reduce(stat_names, {%{}, rng}, fn name, {acc, r} ->
        {f, r} = next_float(r)

        val =
          cond do
            name == peak -> min(100, floor + 50 + floor(f * 30))
            name == dump -> max(1, floor - 10 + floor(f * 15))
            true -> floor + floor(f * 40)
          end

        {Map.put(acc, name, val), r}
      end)

    {stats, rng}
  end

  defp pick(rng, list) do
    {f, rng} = next_float(rng)
    idx = floor(f * length(list))
    {Enum.at(list, idx), rng}
  end

  # ── Mulberry32 PRNG ────────────────────────────────────────────────────────

  @doc false
  @spec mulberry32(non_neg_integer()) :: non_neg_integer()
  def mulberry32(seed) do
    # Returns the initial state (the seed itself — next_float advances it).
    band(seed, 0xFFFFFFFF)
  end

  defp next_float(a) do
    a = band(a + 0x6D2B79F5, 0xFFFFFFFF)
    t = band(bmul(bxor(a, bsr(a, 15)), bor(1, a)), 0xFFFFFFFF)
    t = band(bxor(t, band(bmul(t, bxor(t, bsr(t, 7))), bor(61, t))), 0xFFFFFFFF)
    t2 = band(bxor(t, bsr(t, 14)), 0xFFFFFFFF)
    {t2 / 4_294_967_296, a}
  end

  # FNV-1a hash (matches JavaScript's manual hash in non-Bun builds)
  @spec hash_string(String.t()) :: non_neg_integer()
  def hash_string(s) do
    s
    |> :binary.bin_to_list()
    |> Enum.reduce(2_166_136_261, fn byte, h ->
      band(bmul(bxor(h, byte), 16_777_619), 0xFFFFFFFF)
    end)
    |> bsr(0)
  end

  defp bxor(a, b), do: Bitwise.bxor(a, b)
  defp band(a, b), do: Bitwise.band(a, b)
  defp bor(a, b), do: Bitwise.bor(a, b)
  defp bsr(a, b), do: Bitwise.bsr(a, b)
  defp bmul(a, b), do: band(a * b, 0xFFFFFFFF)
end
