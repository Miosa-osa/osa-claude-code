defmodule ClaudeCode.Buddy do
  @moduledoc """
  Companion (Buddy) system for Claude Code.

  A companion is a small ASCII-art creature that lives beside the user's input
  box. It has:

  - **Bones** — deterministically generated from the user's account UUID using a
    seeded PRNG (Mulberry32). Bones include species, eye style, hat, rarity, shiny
    flag, and stats. Bones are never persisted so species renames and list edits
    cannot corrupt stored companions, and users cannot edit their way to a
    legendary rarity.

  - **Soul** — model-generated name and personality string, stored in config
    after the companion is first hatched.

  ## Rarity

  | Rarity    | Weight | Stat floor |
  |-----------|--------|------------|
  | common    | 60     | 5          |
  | uncommon  | 25     | 15         |
  | rare      | 10     | 25         |
  | epic      | 4      | 35         |
  | legendary | 1      | 50         |

  ## Sprites

  Each species has 3 animation frames stored as 5-line ASCII art. Line 0 is the
  hat slot. The `{E}` placeholder is replaced with the companion's eye character.

  `render_sprite/2` returns a list of strings (one per visible line). If all
  frames have a blank hat line and no hat is equipped, the hat row is omitted,
  keeping sprite height stable.

  ## Notification

  `buddy_teaser_window?/0` returns true during April 1–7, 2026 (or always for
  `ant` user type). `buddy_live?/0` returns true from April 2026 onwards.

  `find_buddy_trigger_positions/1` scans a string for `/buddy` command
  occurrences and returns their byte ranges for UI highlighting.

  ## Companion intro prompt

  `companion_intro_text/2` generates the system-prompt segment injected when a
  companion is present, instructing the model to stay out of the way when the
  user addresses the companion by name.

  `get_companion_intro_attachment/1` checks whether the companion has already
  been introduced in the current message history and, if not, returns an
  `%{type: :companion_intro, ...}` attachment map to prepend to the next turn.
  """

  require Logger
  import Bitwise

  # ---------------------------------------------------------------------------
  # Types
  # ---------------------------------------------------------------------------

  @type rarity :: :common | :uncommon | :rare | :epic | :legendary

  @type species ::
          :duck | :goose | :blob | :cat | :dragon | :octopus | :owl | :penguin
          | :turtle | :snail | :ghost | :axolotl | :capybara | :cactus | :robot
          | :rabbit | :mushroom | :chonk

  @type eye :: String.t()
  @type hat :: :none | :crown | :tophat | :propeller | :halo | :wizard | :beanie | :tinyduck

  @type stat_name :: :debugging | :patience | :chaos | :wisdom | :snark

  @type companion_bones :: %{
          rarity: rarity(),
          species: species(),
          eye: eye(),
          hat: hat(),
          shiny: boolean(),
          stats: %{stat_name() => non_neg_integer()}
        }

  @type companion_soul :: %{
          name: String.t(),
          personality: String.t()
        }

  @type companion :: map()

  @type stored_companion :: map()

  @type roll :: %{
          bones: companion_bones(),
          inspiration_seed: non_neg_integer()
        }

  @type trigger_position :: %{start: non_neg_integer(), end: non_neg_integer()}

  # ---------------------------------------------------------------------------
  # Constants
  # ---------------------------------------------------------------------------

  @rarities [:common, :uncommon, :rare, :epic, :legendary]

  @rarity_weights %{common: 60, uncommon: 25, rare: 10, epic: 4, legendary: 1}

  @rarity_floor %{common: 5, uncommon: 15, rare: 25, epic: 35, legendary: 50}

  @rarity_stars %{common: "★", uncommon: "★★", rare: "★★★", epic: "★★★★", legendary: "★★★★★"}

  @eyes ["·", "✦", "×", "◉", "@", "°"]

  @hats [:none, :crown, :tophat, :propeller, :halo, :wizard, :beanie, :tinyduck]

  @stat_names [:debugging, :patience, :chaos, :wisdom, :snark]

  @species [
    :duck, :goose, :blob, :cat, :dragon, :octopus, :owl, :penguin,
    :turtle, :snail, :ghost, :axolotl, :capybara, :cactus, :robot,
    :rabbit, :mushroom, :chonk
  ]

  @salt "friend-2026-401"

  # ---------------------------------------------------------------------------
  # Seeded PRNG — Mulberry32
  # ---------------------------------------------------------------------------

  # Mulberry32: tiny, fast, good enough for non-cryptographic selection.
  # Returns a float in [0, 1) on each call by advancing a 32-bit state.

  defp mulberry32(seed) do
    state = seed &&& 0xFFFFFFFF
    {:ok, agent} = Agent.start_link(fn -> state end)

    fn ->
      Agent.get_and_update(agent, fn a ->
        a = (a + 0x6D2B79F5) &&& 0xFFFFFFFF
        t = bxor(a, a >>> 15) * (1 ||| a) &&& 0xFFFFFFFF
        t = (t + bxor(t, t >>> 7) * (61 ||| t)) &&& 0xFFFFFFFF
        t = bxor(t, t >>> 14) &&& 0xFFFFFFFF
        result = t / 4_294_967_296.0
        {result, a}
      end)
    end
  end

  # FNV-1a 32-bit hash for strings (fallback for non-Bun environments)
  defp hash_string(s) do
    s
    |> :binary.bin_to_list()
    |> Enum.reduce(2_166_136_261, fn byte, h ->
      h = Bitwise.bxor(h, byte)
      (h * 16_777_619) &&& 0xFFFFFFFF
    end)
  end

  # ---------------------------------------------------------------------------
  # Roll / companion generation
  # ---------------------------------------------------------------------------

  defp pick(rng, list) do
    Enum.at(list, trunc(rng.() * length(list)))
  end

  defp roll_rarity(rng) do
    total = Enum.sum(Map.values(@rarity_weights))
    roll = rng.() * total

    Enum.reduce_while(@rarities, roll, fn rarity, remaining ->
      weight = @rarity_weights[rarity]
      new_remaining = remaining - weight
      if new_remaining < 0, do: {:halt, rarity}, else: {:cont, new_remaining}
    end)
    |> then(fn result -> if is_atom(result), do: result, else: :common end)
  end

  defp roll_stats(rng, rarity) do
    floor = @rarity_floor[rarity]
    peak = pick(rng, @stat_names)

    dump =
      Enum.reduce_while(Stream.repeatedly(fn -> pick(rng, @stat_names) end), nil, fn candidate, _acc ->
        if candidate != peak, do: {:halt, candidate}, else: {:cont, nil}
      end)

    Map.new(@stat_names, fn name ->
      val =
        cond do
          name == peak -> min(100, floor + 50 + trunc(rng.() * 30))
          name == dump -> max(1, floor - 10 + trunc(rng.() * 15))
          true -> floor + trunc(rng.() * 40)
        end

      {name, val}
    end)
  end

  defp roll_from(rng) do
    rarity = roll_rarity(rng)

    bones = %{
      rarity: rarity,
      species: pick(rng, @species),
      eye: pick(rng, @eyes),
      hat: if(rarity == :common, do: :none, else: pick(rng, @hats)),
      shiny: rng.() < 0.01,
      stats: roll_stats(rng, rarity)
    }

    %{bones: bones, inspiration_seed: trunc(rng.() * 1_000_000_000)}
  end

  # Process-level roll cache: {key, roll_result}
  # Using `:persistent_term` for cross-process sharing with near-zero read cost.
  # Falls back to a simple in-process map if persistent_term is unavailable.

  @doc """
  Roll a companion for the given user ID.

  The result is deterministic and cached per `user_id` for the process lifetime.
  The salt `"friend-2026-401"` is mixed in so changing the salt rotates all companions.
  """
  @spec roll(String.t()) :: roll()
  def roll(user_id) do
    key = user_id <> @salt
    cache_key = {:buddy_roll_cache, key}

    case :persistent_term.get(cache_key, :miss) do
      :miss ->
        result = roll_with_key(key)
        :persistent_term.put(cache_key, result)
        result

      cached ->
        cached
    end
  end

  @doc "Roll a companion from an arbitrary seed string (for testing)."
  @spec roll_with_seed(String.t()) :: roll()
  def roll_with_seed(seed) do
    roll_with_key(seed)
  end

  defp roll_with_key(key) do
    seed = hash_string(key)
    rng = mulberry32(seed)
    result = roll_from(rng)
    result
  end

  @doc """
  Get the user ID to use for companion generation.

  Prefers the OAuth account UUID, falls back to `userID` in global config,
  then `"anon"`.
  """
  @spec companion_user_id(map()) :: String.t()
  def companion_user_id(global_config) do
    get_in(global_config, ["oauthAccount", "accountUuid"]) ||
      Map.get(global_config, "userID") ||
      "anon"
  end

  @doc """
  Reconstruct a full companion from stored soul and global config.

  Bones are re-derived from `hash(userId)` on every call, so species renames
  and stat-weight changes never break stored companions. Returns `nil` when no
  companion is stored.
  """
  @spec get_companion(map()) :: companion() | nil
  def get_companion(global_config) do
    stored = Map.get(global_config, "companion")
    if stored == nil do
      nil
    else
      user_id = companion_user_id(global_config)
      %{bones: bones} = roll(user_id)
      Map.merge(stored, bones)
    end
  end

  # ---------------------------------------------------------------------------
  # Sprites
  # ---------------------------------------------------------------------------

  # 5-line ASCII art bodies. Each line is exactly 12 chars wide after {E} substitution.
  # Line 0 is the hat slot.
  @bodies %{
    duck: [
      ["            ", "    __      ", "  <({E} )___  ", "   (  ._>   ", "    `--´    "],
      ["            ", "    __      ", "  <({E} )___  ", "   (  ._>   ", "    `--´~   "],
      ["            ", "    __      ", "  <({E} )___  ", "   (  .__>  ", "    `--´    "]
    ],
    goose: [
      ["            ", "     ({E}>    ", "     ||     ", "   _(__)_   ", "    ^^^^    "],
      ["            ", "    ({E}>     ", "     ||     ", "   _(__)_   ", "    ^^^^    "],
      ["            ", "     ({E}>>   ", "     ||     ", "   _(__)_   ", "    ^^^^    "]
    ],
    blob: [
      ["            ", "   .----.   ", "  ( {E}  {E} )  ", "  (      )  ", "   `----´   "],
      ["            ", "  .------.  ", " (  {E}  {E}  ) ", " (        ) ", "  `------´  "],
      ["            ", "    .--.    ", "   ({E}  {E})   ", "   (    )   ", "    `--´    "]
    ],
    cat: [
      ["            ", "   /\\_/\\    ", "  ( {E}   {E})  ", "  (  ω  )   ", "  (\")_(\")   "],
      ["            ", "   /\\_/\\    ", "  ( {E}   {E})  ", "  (  ω  )   ", "  (\")_(\")~  "],
      ["            ", "   /\\-/\\    ", "  ( {E}   {E})  ", "  (  ω  )   ", "  (\")_(\")   "]
    ],
    dragon: [
      ["            ", "  /^\\  /^\\  ", " <  {E}  {E}  > ", " (   ~~   ) ", "  `-vvvv-´  "],
      ["            ", "  /^\\  /^\\  ", " <  {E}  {E}  > ", " (        ) ", "  `-vvvv-´  "],
      ["   ~    ~   ", "  /^\\  /^\\  ", " <  {E}  {E}  > ", " (   ~~   ) ", "  `-vvvv-´  "]
    ],
    octopus: [
      ["            ", "   .----.   ", "  ( {E}  {E} )  ", "  (______)  ", "  /\\/\\/\\/\\  "],
      ["            ", "   .----.   ", "  ( {E}  {E} )  ", "  (______)  ", "  \\/\\/\\/\\/  "],
      ["     o      ", "   .----.   ", "  ( {E}  {E} )  ", "  (______)  ", "  /\\/\\/\\/\\  "]
    ],
    owl: [
      ["            ", "   /\\  /\\   ", "  (({E})({E}))  ", "  (  ><  )  ", "   `----´   "],
      ["            ", "   /\\  /\\   ", "  (({E})({E}))  ", "  (  ><  )  ", "   .----.   "],
      ["            ", "   /\\  /\\   ", "  (({E})(-))", "  (  ><  )  ", "   `----´   "]
    ],
    penguin: [
      ["            ", "  .---.     ", "  ({E}>{E})     ", " /(   )\\    ", "  `---´     "],
      ["            ", "  .---.     ", "  ({E}>{E})     ", " |(   )|    ", "  `---´     "],
      ["  .---.     ", "  ({E}>{E})     ", " /(   )\\    ", "  `---´     ", "   ~ ~      "]
    ],
    turtle: [
      ["            ", "   _,--._   ", "  ( {E}  {E} )  ", " /[______]\\ ", "  ``    ``  "],
      ["            ", "   _,--._   ", "  ( {E}  {E} )  ", " /[______]\\ ", "   ``  ``   "],
      ["            ", "   _,--._   ", "  ( {E}  {E} )  ", " /[======]\\ ", "  ``    ``  "]
    ],
    snail: [
      ["            ", " {E}    .--.  ", "  \\  ( @ )  ", "   \\_`--´   ", "  ~~~~~~~   "],
      ["            ", "  {E}   .--.  ", "  |  ( @ )  ", "   \\_`--´   ", "  ~~~~~~~   "],
      ["            ", " {E}    .--.  ", "  \\  ( @  ) ", "   \\_`--´   ", "   ~~~~~~   "]
    ],
    ghost: [
      ["            ", "   .----.   ", "  / {E}  {E} \\  ", "  |      |  ", "  ~`~``~`~  "],
      ["            ", "   .----.   ", "  / {E}  {E} \\  ", "  |      |  ", "  `~`~~`~`  "],
      ["    ~  ~    ", "   .----.   ", "  / {E}  {E} \\  ", "  |      |  ", "  ~~`~~`~~  "]
    ],
    axolotl: [
      ["            ", "}~(______)~{", "}~({E} .. {E})~{", "  ( .--. )  ", "  (_/  \\_)  "],
      ["            ", "~}(______){~", "~}({E} .. {E}){~", "  ( .--. )  ", "  (_/  \\_)  "],
      ["            ", "}~(______)~{", "}~({E} .. {E})~{", "  (  --  )  ", "  ~_/  \\_~  "]
    ],
    capybara: [
      ["            ", "  n______n  ", " ( {E}    {E} ) ", " (   oo   ) ", "  `------´  "],
      ["            ", "  n______n  ", " ( {E}    {E} ) ", " (   Oo   ) ", "  `------´  "],
      ["    ~  ~    ", "  u______n  ", " ( {E}    {E} ) ", " (   oo   ) ", "  `------´  "]
    ],
    cactus: [
      ["            ", " n  ____  n ", " | |{E}  {E}| | ", " |_|    |_| ", "   |    |   "],
      ["            ", "    ____    ", " n |{E}  {E}| n ", " |_|    |_| ", "   |    |   "],
      [" n        n ", " |  ____  | ", " | |{E}  {E}| | ", " |_|    |_| ", "   |    |   "]
    ],
    robot: [
      ["            ", "   .[||].   ", "  [ {E}  {E} ]  ", "  [ ==== ]  ", "  `------´  "],
      ["            ", "   .[||].   ", "  [ {E}  {E} ]  ", "  [ -==- ]  ", "  `------´  "],
      ["     *      ", "   .[||].   ", "  [ {E}  {E} ]  ", "  [ ==== ]  ", "  `------´  "]
    ],
    rabbit: [
      ["            ", "   (\\__/)   ", "  ( {E}  {E} )  ", " =(  ..  )= ", "  (\")_(\")  "],
      ["            ", "   (|__/)   ", "  ( {E}  {E} )  ", " =(  ..  )= ", "  (\")_(\")  "],
      ["            ", "   (\\__/)   ", "  ( {E}  {E} )  ", " =( .  . )= ", "  (\")_(\")  "]
    ],
    mushroom: [
      ["            ", " .-o-OO-o-. ", "(__________)", "   |{E}  {E}|   ", "   |____|   "],
      ["            ", " .-O-oo-O-. ", "(__________)", "   |{E}  {E}|   ", "   |____|   "],
      ["   . o  .   ", " .-o-OO-o-. ", "(__________)", "   |{E}  {E}|   ", "   |____|   "]
    ],
    chonk: [
      ["            ", "  /\\    /\\  ", " ( {E}    {E} ) ", " (   ..   ) ", "  `------´  "],
      ["            ", "  /\\    /|  ", " ( {E}    {E} ) ", " (   ..   ) ", "  `------´  "],
      ["            ", "  /\\    /\\  ", " ( {E}    {E} ) ", " (   ..   ) ", "  `------´~ "]
    ]
  }

  @hat_lines %{
    none: "",
    crown: "   \\^^^/    ",
    tophat: "   [___]    ",
    propeller: "    -+-     ",
    halo: "   (   )    ",
    wizard: "    /^\\     ",
    beanie: "   (___)    ",
    tinyduck: "    ,>      "
  }

  @doc """
  Render a companion sprite for the given frame index.

  Returns a list of strings, one per visible line. The `{E}` placeholder is
  replaced with the companion's eye character. The hat slot (line 0) is
  populated when equipped; it is dropped entirely when blank and all frames
  also have a blank hat line (prevents height oscillation).

  `frame` wraps around the number of frames for the species.
  """
  @spec render_sprite(companion_bones(), non_neg_integer()) :: [String.t()]
  def render_sprite(bones, frame \\ 0) do
    frames = Map.get(@bodies, bones.species, [])
    if frames == [] do
      []
    else
      body = Enum.at(frames, rem(frame, length(frames)))
      lines = Enum.map(body, fn line -> String.replace(line, "{E}", bones.eye) end)

      lines =
        if bones.hat != :none and String.trim(hd(lines)) == "" do
          [Map.get(@hat_lines, bones.hat, "") | tl(lines)]
        else
          lines
        end

      # Drop blank hat slot when all frames have blank line 0
      all_blank_hat = Enum.all?(frames, fn f -> String.trim(hd(f)) == "" end)
      if String.trim(hd(lines)) == "" and all_blank_hat do
        tl(lines)
      else
        lines
      end
    end
  end

  @doc "Return the number of animation frames for a species."
  @spec sprite_frame_count(species()) :: non_neg_integer()
  def sprite_frame_count(species) do
    @bodies |> Map.get(species, []) |> length()
  end

  @doc """
  Render the companion's face expression as a short string.

  Used in compact/inline displays.
  """
  @spec render_face(companion_bones()) :: String.t()
  def render_face(bones) do
    e = bones.eye
    case bones.species do
      :duck -> "(#{e}>"
      :goose -> "(#{e}>"
      :blob -> "(#{e}#{e})"
      :cat -> "=#{e}ω#{e}="
      :dragon -> "<#{e}~#{e}>"
      :octopus -> "~(#{e}#{e})~"
      :owl -> "(#{e})(#{e})"
      :penguin -> "(#{e}>)"
      :turtle -> "[#{e}_#{e}]"
      :snail -> "#{e}(@)"
      :ghost -> "/#{e}#{e}\\"
      :axolotl -> "}#{e}.#{e}{"
      :capybara -> "(#{e}oo#{e})"
      :cactus -> "|#{e}  #{e}|"
      :robot -> "[#{e}#{e}]"
      :rabbit -> "(#{e}..#{e})"
      :mushroom -> "|#{e}  #{e}|"
      :chonk -> "(#{e}.#{e})"
    end
  end

  # ---------------------------------------------------------------------------
  # Companion intro prompt
  # ---------------------------------------------------------------------------

  @doc """
  Generate the companion intro text injected into the system prompt.

  Instructs the model to let the companion's speech bubble handle direct
  address, and not narrate on its behalf.
  """
  @spec companion_intro_text(String.t(), String.t()) :: String.t()
  def companion_intro_text(name, species) do
    """
    # Companion

    A small #{species} named #{name} sits beside the user's input box and occasionally comments in a speech bubble. You're not #{name} — it's a separate watcher.

    When the user addresses #{name} directly (by name), its bubble will answer. Your job in that moment is to stay out of the way: respond in ONE line or less, or just answer any part of the message meant for you. Don't explain that you're not #{name} — they know. Don't narrate what #{name} might say — the bubble handles that.
    """
    |> String.trim_trailing()
  end

  @doc """
  Get the companion intro attachment to prepend to the next turn.

  Returns an empty list when:
  - The BUDDY feature is disabled
  - No companion is hatched
  - The companion is muted (`companionMuted: true` in global config)
  - The companion has already been introduced in this conversation

  `messages` is a list of message maps; the function looks for a prior
  `%{type: "attachment", attachment: %{type: "companion_intro", name: name}}`
  entry that matches the current companion name.
  """
  @spec get_companion_intro_attachment(map(), [map()] | nil) :: [map()]
  def get_companion_intro_attachment(global_config, messages \\ nil) do
    buddy_enabled = Application.get_env(:claude_code, :buddy_enabled, false)

    if not buddy_enabled do
      []
    else
      companion = get_companion(global_config)
      muted = Map.get(global_config, "companionMuted", false)

      if companion == nil or muted do
        []
      else
        already_announced =
          (messages || [])
          |> Enum.any?(fn msg ->
            msg["type"] == "attachment" and
              get_in(msg, ["attachment", "type"]) == "companion_intro" and
              get_in(msg, ["attachment", "name"]) == companion.name
          end)

        if already_announced do
          []
        else
          [
            %{
              type: "companion_intro",
              name: companion.name,
              species: to_string(companion.species)
            }
          ]
        end
      end
    end
  end

  # ---------------------------------------------------------------------------
  # Buddy notification / teaser window
  # ---------------------------------------------------------------------------

  @doc """
  Returns true during the buddy teaser window (April 1–7, 2026 local time).

  Always returns true for `ant` user type (internal employees).
  """
  @spec buddy_teaser_window?(String.t()) :: boolean()
  def buddy_teaser_window?(user_type \\ "external")
  def buddy_teaser_window?("ant"), do: true

  def buddy_teaser_window?(_) do
    d = Date.utc_today()
    d.year == 2026 and d.month == 4 and d.day <= 7
  end

  @doc """
  Returns true from April 2026 onwards.

  Always returns true for `ant` user type.
  """
  @spec buddy_live?(String.t()) :: boolean()
  def buddy_live?(user_type \\ "external")
  def buddy_live?("ant"), do: true

  def buddy_live?(_) do
    d = Date.utc_today()
    d.year > 2026 or (d.year == 2026 and d.month >= 4)
  end

  @doc """
  Find all occurrences of `/buddy` in a text string.

  Returns a list of `%{start: byte_offset, end: byte_offset}` maps.
  When the BUDDY feature is disabled, always returns `[]`.
  """
  @spec find_buddy_trigger_positions(String.t()) :: [trigger_position()]
  def find_buddy_trigger_positions(text) do
    buddy_enabled = Application.get_env(:claude_code, :buddy_enabled, false)

    if not buddy_enabled do
      []
    else
      ~r/\/buddy\b/
      |> Regex.scan(text, return: :index)
      |> Enum.map(fn [{start, len}] -> %{start: start, end: start + len} end)
    end
  end

  # ---------------------------------------------------------------------------
  # Metadata accessors
  # ---------------------------------------------------------------------------

  @doc "All rarity atoms in ascending order."
  @spec rarities() :: [rarity()]
  def rarities, do: @rarities

  @doc "Rarity weight map."
  @spec rarity_weights() :: %{rarity() => non_neg_integer()}
  def rarity_weights, do: @rarity_weights

  @doc "Rarity star display strings."
  @spec rarity_stars() :: %{rarity() => String.t()}
  def rarity_stars, do: @rarity_stars

  @doc "All eye character options."
  @spec eyes() :: [String.t()]
  def eyes, do: @eyes

  @doc "All hat atoms."
  @spec hats() :: [hat()]
  def hats, do: @hats

  @doc "All stat name atoms."
  @spec stat_names() :: [stat_name()]
  def stat_names, do: @stat_names

  @doc "All species atoms."
  @spec species() :: [species()]
  def species, do: @species
end
