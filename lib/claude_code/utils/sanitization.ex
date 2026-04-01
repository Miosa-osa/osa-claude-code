defmodule ClaudeCode.Utils.Sanitization do
  @moduledoc """
  Unicode sanitization for hidden-character attack mitigation.

  Ported from: src/utils/sanitization.ts

  ## Overview

  Implements security measures against Unicode-based hidden-character attacks,
  specifically ASCII Smuggling and Hidden Prompt Injection vulnerabilities.

  These attacks use invisible Unicode characters (Tag characters, format
  controls, private-use areas, and noncharacters) to hide malicious
  instructions that are invisible to users but processed by AI models.

  The vulnerability was demonstrated in HackerOne report #3086545 targeting
  Claude Desktop's MCP implementation.

  Reference: https://embracethered.com/blog/posts/2024/hiding-and-finding-text-with-unicode-tags/

  ## Key Functions

    * `partially_sanitize_unicode/1` — Removes dangerous Unicode categories from a string.
    * `recursively_sanitize_unicode/1` — Recursively sanitizes strings inside maps and lists.
  """

  @max_iterations 10

  # Regex patterns for dangerous Unicode ranges
  # Zero-width spaces, LTR/RTL marks (U+200B–U+200F)
  @zwsp_range ~r/[\x{200B}-\x{200F}]/u

  # Directional formatting characters (U+202A–U+202E)
  @dir_format ~r/[\x{202A}-\x{202E}]/u

  # Directional isolates (U+2066–U+2069)
  @dir_isolate ~r/[\x{2066}-\x{2069}]/u

  # Byte order mark (U+FEFF)
  @bom ~r/\x{FEFF}/u

  # BMP private use area (U+E000–U+F8FF)
  @pua ~r/[\x{E000}-\x{F8FF}]/u

  # Unicode format/control/unassigned categories (Cf, Co, Cn) — approximate
  # coverage via the known problematic ranges above since Elixir regex Unicode
  # property classes use PCRE2 which may not support all categories in all builds.
  # Tag characters (U+E0000–U+E007F)
  @tag_chars ~r/[\x{E0000}-\x{E007F}]/u

  @doc """
  Removes dangerous Unicode characters from `prompt` using iterative NFKC
  normalization plus explicit range stripping.

  Raises `RuntimeError` when more than #{@max_iterations} iterations are
  required (which indicates a programming error, not user input).

  ## Examples

      iex> ClaudeCode.Utils.Sanitization.partially_sanitize_unicode("hello\\u200Bworld")
      "helloworld"
  """
  @spec partially_sanitize_unicode(String.t()) :: String.t()
  def partially_sanitize_unicode(prompt) when is_binary(prompt) do
    do_sanitize(prompt, "", 0)
  end

  @spec do_sanitize(String.t(), String.t(), non_neg_integer()) :: String.t()
  defp do_sanitize(current, previous, iterations) when iterations >= @max_iterations do
    if current != previous do
      raise RuntimeError,
        message: "Unicode sanitization reached maximum iterations (#{@max_iterations}) for input: #{String.slice(current, 0, 100)}"
    end

    current
  end

  defp do_sanitize(current, previous, _iterations) when current == previous, do: current

  defp do_sanitize(current, _previous, iterations) do
    next =
      current
      |> :unicode.characters_to_nfc_binary()
      |> ensure_binary()
      |> strip_dangerous_ranges()

    do_sanitize(next, current, iterations + 1)
  end

  @spec ensure_binary(term()) :: String.t()
  defp ensure_binary(b) when is_binary(b), do: b
  defp ensure_binary({:error, b, _}), do: b
  defp ensure_binary({:incomplete, b, _}), do: b
  defp ensure_binary(_), do: ""

  @spec strip_dangerous_ranges(String.t()) :: String.t()
  defp strip_dangerous_ranges(s) do
    s
    |> Regex.replace(@zwsp_range, "")
    |> Regex.replace(@dir_format, "")
    |> Regex.replace(@dir_isolate, "")
    |> Regex.replace(@bom, "")
    |> Regex.replace(@pua, "")
    |> Regex.replace(@tag_chars, "")
  end

  @doc """
  Recursively sanitizes all string values within `value`.

  Handles strings, lists, and maps.  Other primitive types are returned
  unchanged.

  ## Examples

      iex> ClaudeCode.Utils.Sanitization.recursively_sanitize_unicode(%{"key" => "hello\\u200B"})
      %{"key" => "hello"}
  """
  @spec recursively_sanitize_unicode(term()) :: term()
  def recursively_sanitize_unicode(value) when is_binary(value) do
    partially_sanitize_unicode(value)
  end

  def recursively_sanitize_unicode(value) when is_list(value) do
    Enum.map(value, &recursively_sanitize_unicode/1)
  end

  def recursively_sanitize_unicode(value) when is_map(value) do
    Map.new(value, fn {k, v} ->
      {recursively_sanitize_unicode(k), recursively_sanitize_unicode(v)}
    end)
  end

  def recursively_sanitize_unicode(value), do: value
end
