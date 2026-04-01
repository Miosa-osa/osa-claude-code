defmodule ClaudeCode.Views.Spinner do
  @moduledoc """
  Animated spinner and progress message views.

  Ported from: src/components/Spinner/ (12 files)

  Provides animated spinners with rotating verb phrases (the "thinking verbs"
  shown in the Claude Code REPL while the model is processing) and a general
  progress-with-message component.

  ## Spinner behaviour

  Claude Code cycles through a curated list of verbs ("Thinking", "Pondering",
  "Considering", …) together with a frame from the spinner animation sequence.
  The `render_spinner/1` function is intentionally stateless: it receives the
  current frame index and verb index from the caller (typically driven by a
  periodic tick in the UI state machine).

  ## Functions

  - `render_spinner/1` — animated spinner with a verb phrase
  - `render_progress/1` — progress indicator with a message string

  ## Spinner frame sets

  Two frame sets are exposed as module attributes:
  - `@frames_braille` — braille dot animation (default)
  - `@frames_dots` — simple dot animation fallback

  Use `frame_count/1` to get the number of frames in a given set.
  """

  use TermUI.Component

  alias TermUI.Component.RenderNode
  alias TermUI.Renderer.Style

  # ── Animation frames ────────────────────────────────────────────────────────

  # Braille spinner — used by default in terminals with Unicode support.
  @frames_braille ["⣾", "⣽", "⣻", "⢿", "⡿", "⣟", "⣯", "⣷"]

  # Simple dot animation — fallback for limited terminals.
  @frames_dots ["|", "/", "-", "\\"]

  # Classic Ink/React braille alternative used in some Claude Code builds.
  @frames_moon ["🌑", "🌒", "🌓", "🌔", "🌕", "🌖", "🌗", "🌘"]

  # Thinking verbs — match the original TS source list.
  @thinking_verbs [
    "Thinking",
    "Pondering",
    "Considering",
    "Analyzing",
    "Reasoning",
    "Reflecting",
    "Processing",
    "Computing",
    "Calculating",
    "Evaluating",
    "Contemplating",
    "Deliberating",
    "Investigating",
    "Exploring",
    "Examining",
    "Mulling"
  ]

  # ── Styles ─────────────────────────────────────────────────────────────────

  @style_spinner Style.new() |> Style.fg(:cyan)
  @style_verb Style.new() |> Style.fg(:white)
  @style_ellipsis Style.new() |> Style.fg(:bright_black)
  @style_progress_label Style.new() |> Style.fg(:bright_white)
  @style_progress_detail Style.new() |> Style.fg(:bright_black)
  @style_progress_done Style.new() |> Style.fg(:green)

  # ── Public API ──────────────────────────────────────────────────────────────

  @doc """
  Returns the list of braille animation frames.
  """
  @spec braille_frames() :: [String.t()]
  def braille_frames, do: @frames_braille

  @doc """
  Returns the list of dot animation frames.
  """
  @spec dot_frames() :: [String.t()]
  def dot_frames, do: @frames_dots

  @doc """
  Returns the number of frames in the given frame set atom.

  ## Example

      Spinner.frame_count(:braille)  # => 8
      Spinner.frame_count(:dots)     # => 4
  """
  @spec frame_count(:braille | :dots | :moon) :: pos_integer()
  def frame_count(:braille), do: length(@frames_braille)
  def frame_count(:dots), do: length(@frames_dots)
  def frame_count(:moon), do: length(@frames_moon)
  def frame_count(_), do: length(@frames_braille)

  @doc """
  Returns the current verb string for the given verb index.

  Wraps around the verb list automatically.

  ## Example

      Spinner.current_verb(0)   # => "Thinking"
      Spinner.current_verb(17)  # => "Thinking" (wraps)
  """
  @spec current_verb(non_neg_integer()) :: String.t()
  def current_verb(verb_index) do
    Enum.at(@thinking_verbs, rem(verb_index, length(@thinking_verbs)))
  end

  @doc """
  Renders an animated spinner with a verb phrase.

  Accepts a props map with:
  - `:frame_index` — integer, used to pick the spinner frame (required)
  - `:verb_index` — integer, used to pick the thinking verb (default: `0`)
  - `:frames` — atom `:braille` | `:dots` | `:moon` (default: `:braille`)
  - `:custom_message` — override the verb phrase with a fixed string (default: `nil`)
  - `:show_elapsed` — boolean, show elapsed time (default: `false`)
  - `:elapsed_ms` — integer elapsed milliseconds (required if `:show_elapsed` is `true`)

  ## Example

      render_spinner(%{frame_index: 3, verb_index: 2})
      # => "⣻ Considering…"

      render_spinner(%{frame_index: 0, custom_message: "Loading tools"})
      # => "⣾ Loading tools…"
  """
  @spec render_spinner(map()) :: RenderNode.t()
  def render_spinner(props) do
    frame_index = Map.fetch!(props, :frame_index)
    verb_index = Map.get(props, :verb_index, 0)
    frame_set = Map.get(props, :frames, :braille)
    custom_message = Map.get(props, :custom_message)
    show_elapsed = Map.get(props, :show_elapsed, false)
    elapsed_ms = Map.get(props, :elapsed_ms, 0)

    frames = frames_for(frame_set)
    frame = Enum.at(frames, rem(frame_index, length(frames)))
    verb = custom_message || current_verb(verb_index)

    spinner_node = text(frame <> " ", @style_spinner)
    verb_node = text(verb, @style_verb)
    ellipsis_node = text("…", @style_ellipsis)

    elapsed_node =
      if show_elapsed and elapsed_ms > 0 do
        elapsed_str = format_elapsed(elapsed_ms)
        text("  " <> elapsed_str, @style_progress_detail)
      else
        empty()
      end

    stack(:horizontal, [spinner_node, verb_node, ellipsis_node, elapsed_node])
  end

  @doc """
  Renders a progress indicator with a descriptive message.

  Unlike `render_spinner/1`, this component does not animate the spinner
  frame itself — it renders the current state at a given point in time.

  Accepts a props map with:
  - `:message` — string primary label (required)
  - `:detail` — optional secondary detail string (default: `nil`)
  - `:done` — boolean, show a checkmark instead of a spinner (default: `false`)
  - `:frame_index` — integer spinner frame (default: `0`, ignored when `:done` is `true`)
  - `:frames` — atom `:braille` | `:dots` (default: `:braille`)
  - `:error` — boolean, show an error indicator instead (default: `false`)

  ## Example

      render_progress(%{message: "Installing dependencies…", detail: "npm install"})
      render_progress(%{message: "Done.", done: true})
  """
  @spec render_progress(map()) :: RenderNode.t()
  def render_progress(props) do
    message = Map.fetch!(props, :message)
    detail = Map.get(props, :detail)
    done = Map.get(props, :done, false)
    error = Map.get(props, :error, false)
    frame_index = Map.get(props, :frame_index, 0)
    frame_set = Map.get(props, :frames, :braille)

    icon_node =
      cond do
        done -> text("✓ ", @style_progress_done)
        error -> text("✗ ", Style.new() |> Style.fg(:red))
        true ->
          frames = frames_for(frame_set)
          frame = Enum.at(frames, rem(frame_index, length(frames)))
          text(frame <> " ", @style_spinner)
      end

    label_style = if done, do: @style_progress_done, else: @style_progress_label
    label_node = text(message, label_style)

    detail_node =
      if detail do
        text("  " <> detail, @style_progress_detail)
      else
        empty()
      end

    stack(:horizontal, [icon_node, label_node, detail_node])
  end

  # ── TermUI.Component callback ───────────────────────────────────────────────

  @impl TermUI.Component
  def render(props, _area) do
    case Map.get(props, :view) do
      :progress -> render_progress(props)
      _ -> render_spinner(props)
    end
  end

  # ── Private helpers ─────────────────────────────────────────────────────────

  @spec frames_for(atom()) :: [String.t()]
  defp frames_for(:braille), do: @frames_braille
  defp frames_for(:dots), do: @frames_dots
  defp frames_for(:moon), do: @frames_moon
  defp frames_for(_), do: @frames_braille

  @spec format_elapsed(non_neg_integer()) :: String.t()
  defp format_elapsed(ms) when ms < 1_000, do: "#{ms}ms"
  defp format_elapsed(ms) when ms < 60_000, do: "#{Float.round(ms / 1_000, 1)}s"

  defp format_elapsed(ms) do
    seconds = div(ms, 1_000)
    minutes = div(seconds, 60)
    remaining_seconds = rem(seconds, 60)
    "#{minutes}m#{remaining_seconds}s"
  end
end
