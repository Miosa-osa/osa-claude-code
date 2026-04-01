defmodule ClaudeCode.Buddy.Sprites do
  @moduledoc """
  ASCII sprite rendering for companion characters.

  Ported from: src/buddy/sprites.ts

  Each species has 2–3 animation frames.  The `{E}` placeholder in frame
  strings is replaced by the companion's eye character at render time.

  ## Rendering

      bones = %{species: "duck", eye: "·", hat: "none", ...}
      lines = ClaudeCode.Buddy.Sprites.render_sprite(bones, 0)
  """

  alias ClaudeCode.Buddy.Types

  # ── Sprite data ────────────────────────────────────────────────────────────

  # Format: each entry is a list of frames; each frame is a list of 5 strings.
  # `{E}` is substituted with the eye character at render time.
  @bodies %{
    "duck" => [
      ["            ", "    __      ", "  <({E} )___  ", "   (  ._>   ", "    `--´    "],
      ["            ", "    __      ", "  <({E} )___  ", "   (  ._>   ", "    `--´~   "],
      ["            ", "    __      ", "  <({E} )___  ", "   (  .__>  ", "    `--´    "]
    ],
    "goose" => [
      ["            ", "     ({E}>    ", "     ||     ", "   _(__)_   ", "    ^^^^    "],
      ["            ", "    ({E}>     ", "     ||     ", "   _(__)_   ", "    ^^^^    "],
      ["            ", "     ({E}>>   ", "     ||     ", "   _(__)_   ", "    ^^^^    "]
    ],
    "blob" => [
      ["            ", "   .----.   ", "  ( {E}  {E} )  ", "  (      )  ", "   `----´   "],
      ["            ", "  .------.  ", " (  {E}  {E}  ) ", " (        ) ", "  `------´  "],
      ["            ", "    .--.    ", "   ({E}  {E})   ", "   (    )   ", "    `--´    "]
    ],
    "cat" => [
      ["            ", "   /\\_/\\    ", "  ( {E}   {E})  ", "  (  ω  )   ", "  (\")_(\")   "],
      ["            ", "   /\\_/\\    ", "  ( {E}   {E})  ", "  (  ω  )   ", "  (\")_(\")~  "],
      ["            ", "   /\\-/\\    ", "  ( {E}   {E})  ", "  (  ω  )   ", "  (\")_(\")   "]
    ],
    "dragon" => [
      ["            ", "  /^\\  /^\\  ", " <  {E}  {E}  > ", " (   ~~   ) ", "  `-vvvv-´  "],
      ["            ", "  /^\\  /^\\  ", " <  {E}  {E}  > ", " (        ) ", "  `-vvvv-´  "],
      ["   ~    ~   ", "  /^\\  /^\\  ", " <  {E}  {E}  > ", " (   ~~   ) ", "  `-vvvv-´  "]
    ],
    "octopus" => [
      ["            ", "   .----.   ", "  ( {E}  {E} )  ", "  (______)  ", "  /\\/\\/\\/\\  "],
      ["            ", "   .----.   ", "  ( {E}  {E} )  ", "  (______)  ", "  \\/\\/\\/\\/  "],
      ["     o      ", "   .----.   ", "  ( {E}  {E} )  ", "  (______)  ", "  /\\/\\/\\/\\  "]
    ],
    "owl" => [
      ["            ", "   /\\  /\\   ", "  (({E})({E}))  ", "  (  ><  )  ", "   `----´   "],
      ["            ", "   /\\  /\\   ", "  (({E})({E}))  ", "  (  ><  )  ", "   .----.   "],
      ["            ", "   /\\  /\\   ", "  (({E})(-))  ", "  (  ><  )  ", "   `----´   "]
    ],
    "penguin" => [
      ["            ", "  .---.     ", "  ({E}>{E})     ", " /(   )\\    ", "  `---´     "],
      ["            ", "  .---.     ", "  ({E}>{E})     ", " |(   )|    ", "  `---´     "],
      ["  .---.     ", "  ({E}>{E})     ", " /(   )\\    ", "  `---´     ", "   ~ ~      "]
    ],
    "turtle" => [
      ["            ", "   _,--._   ", "  ( {E}  {E} )  ", " /[______]\\ ", "  ``    ``  "],
      ["            ", "   _,--._   ", "  ( {E}  {E} )  ", " /[______]\\ ", "   ``  ``   "],
      ["            ", "   _,--._   ", "  ( {E}  {E} )  ", " /[======]\\ ", "  ``    ``  "]
    ],
    "snail" => [
      ["            ", " {E}    .--.  ", "  \\  ( @ )  ", "   \\_`--´   ", "  ~~~~~~~   "],
      ["            ", "  {E}   .--.  ", "  |  ( @ )  ", "   \\_`--´   ", "  ~~~~~~~   "],
      ["            ", " {E}    .--.  ", "  \\  ( @  ) ", "   \\_`--´   ", "   ~~~~~~   "]
    ],
    "ghost" => [
      ["            ", "   .----.   ", "  / {E}  {E} \\  ", "  |      |  ", "  ~`~``~`~  "],
      ["            ", "   .----.   ", "  / {E}  {E} \\  ", "  |      |  ", "  `~`~~`~`  "],
      ["    ~  ~    ", "   .----.   ", "  / {E}  {E} \\  ", "  |      |  ", "  ~~`~~`~~  "]
    ],
    "axolotl" => [
      ["            ", "}~(______)~{", "}~({E} .. {E})~{", "  ( .--. )  ", "  (_/  \\_)  "],
      ["            ", "~}(______){~", "~}({E} .. {E}){~", "  ( .--. )  ", "  (_/  \\_)  "],
      ["            ", "}~(______)~{", "}~({E} .. {E})~{", "  (  --  )  ", "  ~_/  \\_~  "]
    ],
    "capybara" => [
      ["            ", "  n______n  ", " ( {E}    {E} ) ", " (   oo   ) ", "  `------´  "],
      ["            ", "  n______n  ", " ( {E}    {E} ) ", " (   Oo   ) ", "  `------´  "],
      ["    ~  ~    ", "  u______n  ", " ( {E}    {E} ) ", " (   oo   ) ", "  `------´  "]
    ],
    "cactus" => [
      ["            ", " n  ____  n ", " | |{E}  {E}| | ", " |_|    |_| ", "   |    |   "],
      ["            ", "    ____    ", " n |{E}  {E}| n ", " |_|    |_| ", "   |    |   "],
      [" n        n ", " |  ____  | ", " | |{E}  {E}| | ", " |_|    |_| ", "   |    |   "]
    ],
    "robot" => [
      ["            ", "   .[||].   ", "  [ {E}  {E} ]  ", "  [ ==== ]  ", "  `------´  "],
      ["            ", "   .[||].   ", "  [ {E}  {E} ]  ", "  [ -==- ]  ", "  `------´  "],
      ["     *      ", "   .[||].   ", "  [ {E}  {E} ]  ", "  [ ==== ]  ", "  `------´  "]
    ],
    "rabbit" => [
      ["            ", "   (\\__/)   ", "  ( {E}  {E} )  ", " =(  ..  )= ", "  (\")__(\")  "],
      ["            ", "   (|__/)   ", "  ( {E}  {E} )  ", " =(  ..  )= ", "  (\")__(\")  "],
      ["            ", "   (\\__/)   ", "  ( {E}  {E} )  ", " =( .  . )= ", "  (\")__(\")  "]
    ],
    "mushroom" => [
      ["            ", " .-o-OO-o-. ", "(__________)", "   |{E}  {E}|   ", "   |____|   "],
      ["            ", " .-O-oo-O-. ", "(__________)", "   |{E}  {E}|   ", "   |____|   "],
      ["   . o  .   ", " .-o-OO-o-. ", "(__________)", "   |{E}  {E}|   ", "   |____|   "]
    ],
    "chonk" => [
      ["            ", "  /\\    /\\  ", " ( {E}    {E} ) ", " (   ..   ) ", "  `------´  "],
      ["            ", "  /\\    /|  ", " ( {E}    {E} ) ", " (   ..   ) ", "  `------´  "],
      ["            ", "  /\\    /\\  ", " ( {E}    {E} ) ", " (   ..   ) ", "  `------´~ "]
    ]
  }

  @hat_lines %{
    "none" => "",
    "crown" => "   \\^^^/    ",
    "tophat" => "   [___]    ",
    "propeller" => "    -+-     ",
    "halo" => "   (   )    ",
    "wizard" => "    /^\\     ",
    "beanie" => "   (___)    ",
    "tinyduck" => "    ,>      "
  }

  # ── Public API ─────────────────────────────────────────────────────────────

  @doc """
  Render a companion sprite as a list of text lines.

  `frame` is the animation frame index (wraps around if out of range).

  Mirrors `renderSprite` in `src/buddy/sprites.ts`.
  """
  @spec render_sprite(Types.companion_bones(), non_neg_integer()) :: [String.t()]
  def render_sprite(%{species: species, eye: eye, hat: hat} = _bones, frame \\ 0) do
    frames = Map.get(@bodies, species, [["", "", "", "", ""]])
    body = Enum.at(frames, rem(frame, length(frames)), hd(frames))

    lines = Enum.map(body, &String.replace(&1, "{E}", eye))

    # Apply hat to line 0 when it is blank.
    lines =
      if hat != "none" and String.trim(hd(lines)) == "" do
        [Map.get(@hat_lines, hat, "") | tl(lines)]
      else
        lines
      end

    # Drop blank hat line when ALL frames have a blank line 0.
    all_blank_top = Enum.all?(frames, fn f -> String.trim(hd(f)) == "" end)

    if all_blank_top and String.trim(hd(lines)) == "" do
      tl(lines)
    else
      lines
    end
  end

  @doc """
  Returns the number of animation frames for the given species.

  Mirrors `spriteFrameCount` in `src/buddy/sprites.ts`.
  """
  @spec sprite_frame_count(Types.species()) :: pos_integer()
  def sprite_frame_count(species) do
    @bodies |> Map.get(species, [[]]) |> length()
  end

  @doc """
  Render a compact face string for the companion.

  Mirrors `renderFace` in `src/buddy/sprites.ts`.
  """
  @spec render_face(Types.companion_bones()) :: String.t()
  def render_face(%{species: species, eye: e}) do
    case species do
      s when s in ["duck", "goose"] -> "(#{e}>"
      "blob" -> "(#{e}#{e})"
      "cat" -> "=#{e}ω#{e}="
      "dragon" -> "<#{e}~#{e}>"
      "octopus" -> "~(#{e}#{e})~"
      "owl" -> "(#{e})(#{e})"
      "penguin" -> "(#{e}>)"
      "turtle" -> "[#{e}_#{e}]"
      "snail" -> "#{e}(@)"
      "ghost" -> "/#{e}#{e}\\"
      "axolotl" -> "}#{e}.#{e}{"
      "capybara" -> "(#{e}oo#{e})"
      "cactus" -> "|#{e}  #{e}|"
      "robot" -> "[#{e}#{e}]"
      "rabbit" -> "(#{e}..#{e})"
      "mushroom" -> "|#{e}  #{e}|"
      "chonk" -> "(#{e}.#{e})"
      _ -> "(#{e}#{e})"
    end
  end
end
