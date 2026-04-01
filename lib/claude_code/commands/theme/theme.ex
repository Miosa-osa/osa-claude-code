defmodule ClaudeCode.Commands.Theme do
  @moduledoc """
  `/theme` — change the colour theme.

  Ported from:
    src/commands/theme/index.ts
    src/commands/theme/theme.tsx

  ## Behaviour

  With no argument, returns the list of available themes and the current
  selection (for the CLI to render a picker).

  With a valid theme name argument, applies the theme immediately by
  updating the config and returns a confirmation message.

  ## Available themes

  Mirrors the `ThemeName` union in `src/utils/theme.ts`:

    `:dark`, `:light`, `:dark_dalton`, `:light_dalton`

  The `dark` and `light` variants are the standard dark/light colour schemes.
  The `*_dalton` variants use a colour-blind friendly palette.
  """

  alias ClaudeCode.Utils.Config

  @name "theme"
  @description "Change the theme"
  @type_tag :local_jsx

  @valid_themes ~w(dark light dark-dalton light-dalton)

  # ── Metadata ──────────────────────────────────────────────────────────────

  @spec name() :: String.t()
  def name, do: @name

  @spec description() :: String.t()
  def description, do: @description

  @spec type() :: atom()
  def type, do: @type_tag

  # ── Implementation ────────────────────────────────────────────────────────

  @doc """
  Execute the theme command.

  `args` is the raw argument string.

  Returns:
    * `{:ok, :show_picker, current_theme, themes}` — no argument; render picker
    * `{:ok, :applied, theme_name}` — theme was applied
    * `{:error, String.t()}` — invalid theme name or save failure
  """
  @spec call(String.t(), keyword()) ::
          {:ok, :show_picker, String.t(), [String.t()]}
          | {:ok, :applied, String.t()}
          | {:error, String.t()}
  def call(args \\ "", _opts \\ []) do
    arg = String.trim(args || "")

    if arg == "" do
      current = Config.get(:theme, "dark")
      {:ok, :show_picker, current, @valid_themes}
    else
      apply_theme(arg)
    end
  end

  @doc """
  Apply the given theme name and persist it to the global config.

  Returns `{:ok, :applied, theme_name}` or `{:error, message}`.
  """
  @spec apply_theme(String.t()) :: {:ok, :applied, String.t()} | {:error, String.t()}
  def apply_theme(theme_name) do
    lower = String.downcase(theme_name)

    if lower in @valid_themes do
      case Config.set(:theme, lower) do
        :ok ->
          {:ok, :applied, lower}

        {:error, reason} ->
          {:error, "Failed to save theme: #{inspect(reason)}"}
      end
    else
      list = Enum.join(@valid_themes, ", ")
      {:error, "Unknown theme #{inspect(theme_name)}. Valid themes: #{list}"}
    end
  end

  @doc "Return the list of valid theme names."
  @spec valid_themes() :: [String.t()]
  def valid_themes, do: @valid_themes

  @doc "Return the currently configured theme name."
  @spec current_theme() :: String.t()
  def current_theme, do: Config.get(:theme, "dark")
end
