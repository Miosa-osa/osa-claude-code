defmodule ClaudeCode.Bridge.StatusUtil do
  @moduledoc """
  Utility functions for bridge status display.

  Ported from: src/bridge/bridgeStatusUtil.ts

  Pure functions for building URLs, computing shimmer animation segments,
  deriving status labels, and formatting footer text. No process state.
  """

  @tool_display_expiry_ms 30_000
  @shimmer_interval_ms 150

  # ---------------------------------------------------------------------------
  # Public constants
  # ---------------------------------------------------------------------------

  @doc "How long a tool activity line stays visible after the last tool_start (ms)."
  @spec tool_display_expiry_ms() :: non_neg_integer()
  def tool_display_expiry_ms, do: @tool_display_expiry_ms

  @doc "Interval for the shimmer animation tick (ms)."
  @spec shimmer_interval_ms() :: non_neg_integer()
  def shimmer_interval_ms, do: @shimmer_interval_ms

  # ---------------------------------------------------------------------------
  # Timestamp
  # ---------------------------------------------------------------------------

  @doc "Return the current local time formatted as `HH:MM:SS`."
  @spec timestamp() :: String.t()
  def timestamp do
    %{hour: h, minute: m, second: s} = DateTime.now!("Etc/UTC") |> DateTime.to_time()
    "#{pad2(h)}:#{pad2(m)}:#{pad2(s)}"
  end

  # ---------------------------------------------------------------------------
  # URL builders
  # ---------------------------------------------------------------------------

  @doc "Build the connect URL shown when the bridge is idle."
  @spec build_connect_url(String.t(), String.t() | nil) :: String.t()
  def build_connect_url(environment_id, ingress_url \\ nil) do
    base = claude_ai_base_url(ingress_url)
    "#{base}/code?bridge=#{environment_id}"
  end

  @doc "Build the session URL shown when a session is attached."
  @spec build_session_url(String.t(), String.t(), String.t() | nil) :: String.t()
  def build_session_url(session_id, environment_id, ingress_url \\ nil) do
    base = remote_session_url(session_id, ingress_url)
    "#{base}?bridge=#{environment_id}"
  end

  # ---------------------------------------------------------------------------
  # Shimmer helpers
  # ---------------------------------------------------------------------------

  @doc "Compute the glimmer index for a reverse-sweep shimmer animation."
  @spec compute_glimmer_index(non_neg_integer(), non_neg_integer()) :: integer()
  def compute_glimmer_index(tick, message_width) do
    cycle_length = message_width + 20
    message_width + 10 - rem(tick, cycle_length)
  end

  @doc """
  Split text into three segments by visual column position for shimmer rendering.

  Returns `%{before: string, shimmer: string, after: string}`.
  """
  @spec compute_shimmer_segments(String.t(), integer()) ::
          %{before: String.t(), shimmer: String.t(), after: String.t()}
  def compute_shimmer_segments(text, glimmer_index) do
    chars = String.graphemes(text)
    message_width = length(chars)
    shimmer_start = glimmer_index - 1
    shimmer_end = glimmer_index + 1

    if shimmer_start >= message_width or shimmer_end < 0 do
      %{before: text, shimmer: "", after: ""}
    else
      clamped_start = max(0, shimmer_start)

      {before, shimmer, after_text, _pos} =
        Enum.reduce(chars, {"", "", "", 0}, fn ch, {b, sh, af, col} ->
          # Each grapheme is width 1 for ASCII; CJK would need a lookup
          seg_width = grapheme_width(ch)

          cond do
            col + seg_width <= clamped_start -> {b <> ch, sh, af, col + seg_width}
            col > shimmer_end -> {b, sh, af <> ch, col + seg_width}
            true -> {b, sh <> ch, af, col + seg_width}
          end
        end)

      %{before: before, shimmer: shimmer, after: after_text}
    end
  end

  # ---------------------------------------------------------------------------
  # Status info
  # ---------------------------------------------------------------------------

  @type status_state :: :idle | :attached | :titled | :reconnecting | :failed

  @type status_info :: %{
          label: String.t(),
          color: :error | :warning | :success
        }

  @doc "Derive a status label and color from the bridge connection state."
  @spec get_bridge_status(map()) :: status_info()
  def get_bridge_status(%{error: error} = _opts) when not is_nil(error) do
    %{label: "Remote Control failed", color: :error}
  end

  def get_bridge_status(%{reconnecting: true}) do
    %{label: "Remote Control reconnecting", color: :warning}
  end

  def get_bridge_status(%{session_active: true}) do
    %{label: "Remote Control active", color: :success}
  end

  def get_bridge_status(%{connected: true}) do
    %{label: "Remote Control active", color: :success}
  end

  def get_bridge_status(_) do
    %{label: "Remote Control connecting\u2026", color: :warning}
  end

  # ---------------------------------------------------------------------------
  # Footer text
  # ---------------------------------------------------------------------------

  @doc "Footer text shown when bridge is idle (Ready state)."
  @spec idle_footer_text(String.t()) :: String.t()
  def idle_footer_text(url), do: "Code everywhere with the Claude app or #{url}"

  @doc "Footer text shown when a session is active (Connected state)."
  @spec active_footer_text(String.t()) :: String.t()
  def active_footer_text(url), do: "Continue coding in the Claude app or #{url}"

  @doc "Footer text shown when the bridge has failed."
  @spec failed_footer_text() :: String.t()
  def failed_footer_text, do: "Something went wrong, please try again"

  # ---------------------------------------------------------------------------
  # Duration / truncation formatters
  # ---------------------------------------------------------------------------

  @doc "Format a millisecond duration as a human-readable string (e.g. \"5m 30s\")."
  @spec format_duration(non_neg_integer()) :: String.t()
  def format_duration(ms) when ms < 60_000, do: "#{round(ms / 1_000)}s"

  def format_duration(ms) do
    m = div(ms, 60_000)
    s = round(rem(ms, 60_000) / 1_000)
    if s > 0, do: "#{m}m #{s}s", else: "#{m}m"
  end

  @doc "Truncate `text` to `max_cols` visual columns using grapheme segmentation."
  @spec truncate_to_width(String.t(), non_neg_integer()) :: String.t()
  def truncate_to_width(text, max_cols) do
    {result, _width} =
      Enum.reduce_while(String.graphemes(text), {"", 0}, fn ch, {acc, width} ->
        w = grapheme_width(ch)

        if width + w <= max_cols do
          {:cont, {acc <> ch, width + w}}
        else
          {:halt, {acc, width}}
        end
      end)

    result
  end

  @doc "Abbreviate a tool activity summary for the trail display (max 30 cols)."
  @spec abbreviate_activity(String.t()) :: String.t()
  def abbreviate_activity(summary), do: truncate_to_width(summary, 30)

  # ---------------------------------------------------------------------------
  # OSC 8 hyperlink helper
  # ---------------------------------------------------------------------------

  @doc "Wrap text in an OSC 8 terminal hyperlink. Zero visual width for layout purposes."
  @spec wrap_osc8_link(String.t(), String.t()) :: String.t()
  def wrap_osc8_link(text, url), do: "\e]8;;#{url}\a#{text}\e]8;;\a"

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  defp pad2(n), do: String.pad_leading(Integer.to_string(n), 2, "0")

  defp claude_ai_base_url(nil), do: Application.get_env(:claude_code, :claude_ai_base_url, "https://claude.ai")
  defp claude_ai_base_url(url), do: url

  defp remote_session_url(session_id, ingress_url) do
    # Apply cse_ → session_ retag if the shim is active.
    compat_id = ClaudeCode.Bridge.SessionIdCompat.to_compat_session_id(session_id)
    base = claude_ai_base_url(ingress_url)
    "#{base}/code/sessions/#{compat_id}"
  end

  # Approximate visual width: 2 for CJK / wide chars, 1 for everything else.
  defp grapheme_width(ch) do
    case ch do
      <<cp::utf8>> when cp >= 0x1100 and cp <= 0x115F -> 2
      <<cp::utf8>> when cp >= 0x2E80 and cp <= 0x303E -> 2
      <<cp::utf8>> when cp >= 0x3040 and cp <= 0x33FF -> 2
      <<cp::utf8>> when cp >= 0x3400 and cp <= 0x4DBF -> 2
      <<cp::utf8>> when cp >= 0x4E00 and cp <= 0x9FFF -> 2
      <<cp::utf8>> when cp >= 0xF900 and cp <= 0xFAFF -> 2
      <<cp::utf8>> when cp >= 0xFF01 and cp <= 0xFF60 -> 2
      <<cp::utf8>> when cp >= 0xFFE0 and cp <= 0xFFE6 -> 2
      <<cp::utf8>> when cp >= 0x1F300 and cp <= 0x1F9FF -> 2
      _ -> 1
    end
  end
end
