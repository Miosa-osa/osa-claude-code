defmodule ClaudeCode.Utils.Intl do
  @moduledoc """
  Unicode text segmentation and locale utilities.

  Ported from: src/utils/intl.ts

  ## Overview

  Provides helpers for Unicode grapheme-cluster extraction and process-lifetime
  locale information, analogous to the JS `Intl` built-ins used in the
  TypeScript source.

  In Elixir, grapheme segmentation is handled by the built-in `String` module
  which uses Unicode grapheme boundaries.  Locale and timezone information is
  read from environment variables and POSIX APIs.

  ## Key Functions

    * `first_grapheme/1` — First grapheme cluster in a string.
    * `last_grapheme/1` — Last grapheme cluster in a string.
    * `get_graphemes/1` — All grapheme clusters in a string.
    * `get_time_zone/0` — System timezone (cached for the process lifetime).
    * `get_system_locale_language/0` — System locale language subtag (e.g. `"en"`).
  """

  @doc """
  Returns the first grapheme cluster of `text`, or `""` for empty input.

  ## Examples

      iex> ClaudeCode.Utils.Intl.first_grapheme("hello")
      "h"

      iex> ClaudeCode.Utils.Intl.first_grapheme("")
      ""
  """
  @spec first_grapheme(String.t()) :: String.t()
  def first_grapheme(""), do: ""

  def first_grapheme(text) when is_binary(text) do
    case String.next_grapheme(text) do
      {grapheme, _rest} -> grapheme
      nil -> ""
    end
  end

  @doc """
  Returns the last grapheme cluster of `text`, or `""` for empty input.

  ## Examples

      iex> ClaudeCode.Utils.Intl.last_grapheme("hello")
      "o"

      iex> ClaudeCode.Utils.Intl.last_grapheme("")
      ""
  """
  @spec last_grapheme(String.t()) :: String.t()
  def last_grapheme(""), do: ""

  def last_grapheme(text) when is_binary(text) do
    text
    |> String.graphemes()
    |> List.last()
    |> case do
      nil -> ""
      g -> g
    end
  end

  @doc """
  Returns all grapheme clusters in `text` as a list.
  """
  @spec get_graphemes(String.t()) :: [String.t()]
  def get_graphemes(text) when is_binary(text) do
    String.graphemes(text)
  end

  @doc """
  Returns the system timezone string (e.g. `"America/New_York"`).

  The result is cached in the process dictionary after the first call.
  Falls back to `"UTC"` when the timezone cannot be determined.
  """
  @spec get_time_zone() :: String.t()
  def get_time_zone do
    case Process.get(:claude_cached_timezone) do
      nil ->
        tz = detect_timezone()
        Process.put(:claude_cached_timezone, tz)
        tz

      cached ->
        cached
    end
  end

  @doc """
  Returns the BCP 47 language subtag from the system locale (e.g. `"en"`,
  `"ja"`), or `nil` when the locale cannot be determined.

  The result is cached in the process dictionary after the first call.
  """
  @spec get_system_locale_language() :: String.t() | nil
  def get_system_locale_language do
    case Process.get(:claude_cached_locale_language) do
      :cached_nil ->
        nil

      nil ->
        lang = detect_locale_language()
        Process.put(:claude_cached_locale_language, if(is_nil(lang), do: :cached_nil, else: lang))
        lang

      cached ->
        cached
    end
  end

  # ---------------------------------------------------------------------------
  # Private
  # ---------------------------------------------------------------------------

  @spec detect_timezone() :: String.t()
  defp detect_timezone do
    # Try TZ environment variable first
    tz_env = System.get_env("TZ")

    if is_binary(tz_env) and tz_env != "" do
      tz_env
    else
      # Try reading /etc/timezone (Debian/Ubuntu)
      case File.read("/etc/timezone") do
        {:ok, tz} ->
          String.trim(tz)

        {:error, _} ->
          # Try /etc/localtime symlink target
          case :file.read_link("/etc/localtime") do
            {:ok, link} ->
              link_str = to_string(link)
              # Extract timezone from path like /usr/share/zoneinfo/America/New_York
              Regex.run(~r/zoneinfo\/(.+)$/, link_str, capture: :all_but_first)
              |> case do
                [tz] -> tz
                _ -> "UTC"
              end

            {:error, _} ->
              "UTC"
          end
      end
    end
  end

  @spec detect_locale_language() :: String.t() | nil
  defp detect_locale_language do
    # Check LANG, LC_ALL, LC_MESSAGES in order
    lang_env =
      System.get_env("LC_ALL") ||
        System.get_env("LC_MESSAGES") ||
        System.get_env("LANG") ||
        System.get_env("LANGUAGE")

    if is_binary(lang_env) and lang_env != "" do
      # Parse language from locale string like "en_US.UTF-8"
      case Regex.run(~r/^([a-zA-Z]+)/, lang_env) do
        [_, lang] -> String.downcase(lang)
        _ -> nil
      end
    else
      nil
    end
  end
end
