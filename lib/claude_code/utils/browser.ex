defmodule ClaudeCode.Utils.Browser do
  @moduledoc """
  System browser and path opener utilities.

  Ported from: src/utils/browser.ts

  ## Overview

  Provides `open_browser/1` for opening URLs in the system's default browser,
  and `open_path/1` for opening file or folder paths with the system's default
  handler.

  URL validation ensures only `http://` and `https://` schemes are accepted.
  The `BROWSER` environment variable overrides the default browser command.

  ## Platform Support

    * macOS: `open`
    * Linux: `xdg-open`
    * Windows: `rundll32 url,OpenURL` (or `BROWSER` env var)

  ## Key Functions

    * `open_browser/1` — Opens a URL in the default (or overridden) browser.
    * `open_path/1` — Opens a file/directory path via the system handler.
  """

  @doc """
  Opens `url` in the system's default browser.

  Validates that the URL uses `http://` or `https://` before opening.
  Honours the `BROWSER` environment variable as a browser command override.

  Returns `true` on success or `false` if the command fails, the URL is
  invalid, or any other error occurs.

  ## Examples

      iex> ClaudeCode.Utils.Browser.open_browser("not-a-url")
      false
  """
  @spec open_browser(String.t()) :: boolean()
  def open_browser(url) when is_binary(url) do
    case validate_url(url) do
      :ok ->
        browser_env = System.get_env("BROWSER")
        platform = detect_platform()

        try do
          case platform do
            :windows ->
              if browser_env do
                {_out, code} = System.cmd(browser_env, ["\"#{url}\""])
                code == 0
              else
                {_out, code} = System.cmd("rundll32", ["url,OpenURL", url])
                code == 0
              end

            _ ->
              command = browser_env || (if platform == :macos, do: "open", else: "xdg-open")
              {_out, code} = System.cmd(command, [url])
              code == 0
          end
        rescue
          _ -> false
        end

      {:error, _reason} ->
        false
    end
  end

  @doc """
  Opens `path` (a file or directory) using the system's default handler.

  Uses `open` on macOS, `explorer` on Windows, and `xdg-open` on Linux.

  Returns `true` on success, `false` otherwise.

  ## Examples

      iex> ClaudeCode.Utils.Browser.open_path("/nonexistent/path")
      false
  """
  @spec open_path(String.t()) :: boolean()
  def open_path(path) when is_binary(path) do
    platform = detect_platform()

    try do
      case platform do
        :windows ->
          {_out, code} = System.cmd("explorer", [path])
          code == 0

        :macos ->
          {_out, code} = System.cmd("open", [path])
          code == 0

        _ ->
          {_out, code} = System.cmd("xdg-open", [path])
          code == 0
      end
    rescue
      _ -> false
    end
  end

  # ---------------------------------------------------------------------------
  # Private
  # ---------------------------------------------------------------------------

  @spec validate_url(String.t()) :: :ok | {:error, String.t()}
  defp validate_url(url) do
    uri = URI.parse(url)

    cond do
      is_nil(uri.scheme) or is_nil(uri.host) ->
        {:error, "Invalid URL format: #{url}"}

      uri.scheme not in ["http", "https"] ->
        {:error, "Invalid URL protocol: must use http:// or https://, got #{uri.scheme}:"}

      true ->
        :ok
    end
  end

  @spec detect_platform() :: :macos | :windows | :linux
  defp detect_platform do
    case :os.type() do
      {:win32, _} -> :windows
      {:unix, :darwin} -> :macos
      _ -> :linux
    end
  end
end
