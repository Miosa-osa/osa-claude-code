defmodule ClaudeCode.Utils.Plugins.ParseMarketplaceInput do
  @moduledoc """
  Parse a marketplace input string into a `MarketplaceSource` map.

  Mirrors `plugins/parseMarketplaceInput.ts`.

  Handles various input formats:
  - Git SSH URLs (`user@host:path` or `user@host:path.git`, optionally with `#ref`)
  - HTTP/HTTPS URLs (`.git` suffix → `source: "git"`, otherwise `source: "url"`)
  - GitHub shorthand (`owner/repo` or `owner/repo#ref` or `owner/repo@ref`)
  - Local `.json` file paths → `source: "file"`
  - Local directory paths → `source: "directory"`

  Returns:
  - `{:ok, source_map}` — recognized format
  - `{:error, message}` — recognized but invalid (e.g., path not found)
  - `:unknown` — format not recognized
  """

  @doc """
  Parse `input` into a marketplace source.
  """
  @spec parse_marketplace_input(String.t()) ::
          {:ok, map()} | {:error, String.t()} | :unknown
  def parse_marketplace_input(input) when is_binary(input) do
    trimmed = String.trim(input)

    cond do
      # Git SSH URL: user@host:path or user@host:path.git
      match_ssh_url(trimmed) ->
        parse_ssh_url(trimmed)

      # HTTP/HTTPS URL
      String.starts_with?(trimmed, "http://") or String.starts_with?(trimmed, "https://") ->
        parse_https_url(trimmed)

      # Local path
      local_path?(trimmed) ->
        parse_local_path(trimmed)

      # GitHub shorthand: owner/repo (no leading @, must contain /)
      String.contains?(trimmed, "/") and not String.starts_with?(trimmed, "@") ->
        if String.contains?(trimmed, ":") do
          :unknown
        else
          parse_github_shorthand(trimmed)
        end

      true ->
        :unknown
    end
  end

  # ---------------------------------------------------------------------------
  # SSH URL
  # ---------------------------------------------------------------------------

  defp match_ssh_url(input) do
    # user@host:path, optionally ending .git, optionally with #ref
    Regex.match?(~r/^[a-zA-Z0-9._\-]+@[^:]+:.+?(?:\.git)?(?:#.+)?$/, input)
  end

  defp parse_ssh_url(trimmed) do
    case Regex.run(~r/^([a-zA-Z0-9._\-]+@[^:]+:.+?(?:\.git)?)(#(.+))?$/, trimmed) do
      [_, url, _, ref] when ref != "" ->
        {:ok, %{"source" => "git", "url" => url, "ref" => ref}}

      [_, url | _] ->
        {:ok, %{"source" => "git", "url" => url}}

      _ ->
        :unknown
    end
  end

  # ---------------------------------------------------------------------------
  # HTTPS URL
  # ---------------------------------------------------------------------------

  defp parse_https_url(trimmed) do
    # Extract fragment (ref) from URL
    {url_without_fragment, ref} =
      case Regex.run(~r/^([^#]+)(?:#(.+))?$/, trimmed) do
        [_, url, ref] when ref != "" -> {url, ref}
        [_, url | _] -> {url, nil}
        _ -> {trimmed, nil}
      end

    # .git suffix or /_git/ path → clone via git source type
    if String.ends_with?(url_without_fragment, ".git") or
         String.contains?(url_without_fragment, "/_git/") do
      if ref do
        {:ok, %{"source" => "git", "url" => url_without_fragment, "ref" => ref}}
      else
        {:ok, %{"source" => "git", "url" => url_without_fragment}}
      end
    else
      # Check if it's a github.com URL matching owner/repo pattern
      case URI.parse(url_without_fragment) do
        %URI{host: host, path: path}
        when host in ["github.com", "www.github.com"] ->
          case Regex.run(~r/^\/([^\/]+\/[^\/]+?)(\/|\.git|$)/, path || "") do
            [_, _repo | _] ->
              # HTTPS GitHub URL — keep as git source, add .git suffix if needed
              git_url =
                if String.ends_with?(url_without_fragment, ".git"),
                  do: url_without_fragment,
                  else: "#{url_without_fragment}.git"

              if ref do
                {:ok, %{"source" => "git", "url" => git_url, "ref" => ref}}
              else
                {:ok, %{"source" => "git", "url" => git_url}}
              end

            _ ->
              {:ok, %{"source" => "url", "url" => url_without_fragment}}
          end

        _ ->
          {:ok, %{"source" => "url", "url" => url_without_fragment}}
      end
    end
  end

  # ---------------------------------------------------------------------------
  # Local path
  # ---------------------------------------------------------------------------

  defp local_path?(input) do
    String.starts_with?(input, "./") or
      String.starts_with?(input, "../") or
      String.starts_with?(input, "/") or
      String.starts_with?(input, "~") or
      windows_path?(input)
  end

  defp windows_path?(input) do
    case :os.type() do
      {:win32, _} ->
        String.starts_with?(input, ".\\") or
          String.starts_with?(input, "..\\") or
          Regex.match?(~r/^[a-zA-Z]:[\/\\]/, input)

      _ ->
        false
    end
  end

  defp parse_local_path(trimmed) do
    # Expand tilde
    expanded =
      if String.starts_with?(trimmed, "~") do
        String.replace_prefix(trimmed, "~", System.user_home!())
      else
        trimmed
      end

    resolved = Path.expand(expanded)

    cond do
      not File.exists?(resolved) ->
        {:error, "Path does not exist: #{resolved}"}

      File.dir?(resolved) ->
        {:ok, %{"source" => "directory", "path" => resolved}}

      File.regular?(resolved) ->
        if String.ends_with?(resolved, ".json") do
          {:ok, %{"source" => "file", "path" => resolved}}
        else
          {:error, "File path must point to a .json file (marketplace.json), but got: #{resolved}"}
        end

      true ->
        {:error, "Path is neither a file nor a directory: #{resolved}"}
    end
  end

  # ---------------------------------------------------------------------------
  # GitHub shorthand
  # ---------------------------------------------------------------------------

  defp parse_github_shorthand(trimmed) do
    # owner/repo, optionally with #ref or @ref
    case Regex.run(~r/^([^#@]+)(?:[#@](.+))?$/, trimmed) do
      [_, repo, ref] when ref != "" ->
        {:ok, %{"source" => "github", "repo" => repo, "ref" => ref}}

      [_, repo | _] ->
        {:ok, %{"source" => "github", "repo" => repo}}

      _ ->
        :unknown
    end
  end
end
