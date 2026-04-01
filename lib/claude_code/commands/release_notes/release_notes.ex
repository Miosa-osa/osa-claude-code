defmodule ClaudeCode.Commands.ReleaseNotes do
  @moduledoc """
  Release notes display command — shows the changelog for recent Claude Code
  versions, fetching from the changelog URL when possible.

  Ported from: src/commands/release-notes/release-notes.ts

  The TS source:
  1. Tries to fetch the latest changelog with a 500ms timeout.
  2. On success, parses and displays all release notes.
  3. On timeout/failure, falls back to locally stored notes.
  4. If nothing is available, shows the changelog URL.

  Changelog URL: https://github.com/anthropics/claude-code/releases
  """

  require Logger

  @changelog_url "https://github.com/anthropics/claude-code/releases"
  # 500 ms — mirrors the TS source timeout
  @fetch_timeout_ms 500
  @changelog_cache_file "changelog_cache.json"

  # ─────────────────────────────────────────────────────────────────────────────
  # Command metadata
  # ─────────────────────────────────────────────────────────────────────────────

  def name, do: "release-notes"
  def description, do: "View release notes"
  def supports_non_interactive?, do: true

  # ─────────────────────────────────────────────────────────────────────────────
  # Entry point
  # ─────────────────────────────────────────────────────────────────────────────

  @doc """
  Return the release notes as a formatted string.

  Attempts a quick network fetch first (500 ms timeout). Falls back to
  the locally cached notes. If neither is available, returns the changelog
  URL.
  """
  @spec run() :: {:ok, String.t()}
  def run do
    # Attempt fresh fetch with a hard 500ms timeout.
    fresh_notes =
      case fetch_with_timeout() do
        {:ok, notes} -> notes
        _ -> []
      end

    if fresh_notes != [] do
      {:ok, format_release_notes(fresh_notes)}
    else
      # Fall back to cache
      cached = load_cached_notes()

      if cached != [] do
        {:ok, format_release_notes(cached)}
      else
        {:ok, "See the full changelog at: #{@changelog_url}"}
      end
    end
  end

  # ─────────────────────────────────────────────────────────────────────────────
  # Fetch
  # ─────────────────────────────────────────────────────────────────────────────

  defp fetch_with_timeout do
    task = Task.async(fn -> fetch_and_store_changelog() end)

    case Task.yield(task, @fetch_timeout_ms) do
      {:ok, result} -> result
      nil ->
        Task.shutdown(task, :brutal_kill)
        {:error, :timeout}
    end
  end

  @doc "Fetch the changelog from GitHub releases API and store it locally."
  @spec fetch_and_store_changelog() :: {:ok, [[String.t()]]} | {:error, term()}
  def fetch_and_store_changelog do
    api_url = "https://api.github.com/repos/anthropics/claude-code/releases"

    case :httpc.request(
           :get,
           {String.to_charlist(api_url),
            [{"User-Agent", "claude-code/elixir"}]},
           [{:timeout, 5_000}],
           []
         ) do
      {:ok, {{_, 200, _}, _, body}} ->
        case Jason.decode(to_string(body)) do
          {:ok, releases} when is_list(releases) ->
            notes = parse_github_releases(releases)
            store_changelog(notes)
            {:ok, notes}

          _ ->
            {:error, :parse_error}
        end

      _ ->
        {:error, :fetch_error}
    end
  rescue
    e ->
      Logger.debug("[ReleaseNotes] Fetch error: #{Exception.message(e)}")
      {:error, Exception.message(e)}
  end

  defp parse_github_releases(releases) do
    releases
    |> Enum.filter(&(not Map.get(&1, "draft", false)))
    |> Enum.map(fn release ->
      version = Map.get(release, "tag_name", "unknown") |> String.trim_leading("v")
      body = Map.get(release, "body", "")
      notes = extract_bullet_points(body)
      [version | notes]
    end)
    |> Enum.reject(&(length(&1) < 2))
  end

  defp extract_bullet_points(text) do
    text
    |> String.split("\n")
    |> Enum.map(&String.trim/1)
    |> Enum.filter(&String.starts_with?(&1, "- "))
    |> Enum.map(&String.trim_leading(&1, "- "))
  end

  # ─────────────────────────────────────────────────────────────────────────────
  # Local cache
  # ─────────────────────────────────────────────────────────────────────────────

  defp cache_path do
    Path.join(ClaudeCode.Utils.Config.config_home_dir(), @changelog_cache_file)
  end

  defp store_changelog(notes) do
    path = cache_path()
    File.mkdir_p!(Path.dirname(path))

    case Jason.encode(notes) do
      {:ok, json} ->
        File.write(path, json)

      _ ->
        :ok
    end
  rescue
    _ -> :ok
  end

  defp load_cached_notes do
    case File.read(cache_path()) do
      {:ok, content} ->
        case Jason.decode(content) do
          {:ok, notes} when is_list(notes) -> notes
          _ -> []
        end

      _ ->
        []
    end
  end

  # ─────────────────────────────────────────────────────────────────────────────
  # Formatting
  # ─────────────────────────────────────────────────────────────────────────────

  @doc "Format a list of `[version, note1, note2, ...]` tuples into a string."
  @spec format_release_notes([[String.t()]]) :: String.t()
  def format_release_notes(notes) do
    notes
    |> Enum.map(fn [version | bullet_points] ->
      header = "Version #{version}:"

      bullets =
        bullet_points
        |> Enum.map(&"· #{&1}")
        |> Enum.join("\n")

      "#{header}\n#{bullets}"
    end)
    |> Enum.join("\n\n")
  end

  @doc "Changelog URL."
  def changelog_url, do: @changelog_url
end
