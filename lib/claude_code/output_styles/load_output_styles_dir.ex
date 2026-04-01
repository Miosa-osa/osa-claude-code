defmodule ClaudeCode.OutputStyles.LoadOutputStylesDir do
  @moduledoc """
  Load custom output styles from `.claude/output-styles/` directories.

  Ported from: src/outputStyles/loadOutputStylesDir.ts

  Scans two locations for `*.md` files and converts them to output style
  configurations:

  * `~/.claude/output-styles/` — user-global styles
  * `<project>/.claude/output-styles/` — project-local styles (override user)

  Each Markdown file's basename (minus `.md`) becomes the style name. The
  file content becomes the prompt. Frontmatter keys supported:

  * `name` – override the display name (defaults to basename)
  * `description` – human-readable description
  * `keep-coding-instructions` – boolean; preserve coding instructions when
    this style is active

  Results are memoised per `cwd` in the process dictionary (matching the
  lodash `memoize` in the TypeScript source).

  Mirrors `getOutputStyleDirStyles` in `src/outputStyles/loadOutputStylesDir.ts`.
  """

  require Logger

  @typedoc "A single parsed output style configuration."
  @type output_style_config :: %{
          name: String.t(),
          description: String.t(),
          prompt: String.t(),
          source: :user | :project,
          keep_coding_instructions: boolean() | nil
        }

  # ── Public API ─────────────────────────────────────────────────────────────

  @doc """
  Load all output styles visible from `cwd`.

  Returns a list of `output_style_config` maps. Project styles override user
  styles of the same name (last writer wins in the merged list, with project
  styles appended after user styles).

  Results are memoised per `cwd` in the calling process's dictionary.
  Call `clear_cache/0` to invalidate.

  Mirrors `getOutputStyleDirStyles` in `src/outputStyles/loadOutputStylesDir.ts`.
  """
  @spec get_output_style_dir_styles(String.t()) :: [output_style_config()]
  def get_output_style_dir_styles(cwd) do
    cache_key = {:output_styles_cache, cwd}

    case Process.get(cache_key) do
      nil ->
        styles = load_styles(cwd)
        Process.put(cache_key, styles)
        styles

      cached ->
        cached
    end
  end

  @doc """
  Clear the memoised output style cache for all `cwd` values.

  Mirrors `clearOutputStyleCaches` in `src/outputStyles/loadOutputStylesDir.ts`.
  """
  @spec clear_cache() :: :ok
  def clear_cache do
    Process.get_keys()
    |> Enum.filter(fn
      {:output_styles_cache, _} -> true
      _ -> false
    end)
    |> Enum.each(&Process.delete/1)

    :ok
  end

  # ── Private helpers ─────────────────────────────────────────────────────────

  defp load_styles(cwd) do
    user_dir = Path.join([System.user_home!(), ".claude", "output-styles"])
    project_dir = Path.join([cwd, ".claude", "output-styles"])

    # User styles first; project styles override via last-wins list
    user_styles = load_styles_from_dir(user_dir, :user)
    project_styles = load_styles_from_dir(project_dir, :project)

    user_styles ++ project_styles
  end

  defp load_styles_from_dir(dir, source) do
    if File.dir?(dir) do
      case File.ls(dir) do
        {:ok, files} ->
          files
          |> Enum.filter(&String.ends_with?(&1, ".md"))
          |> Enum.sort()
          |> Enum.flat_map(fn filename ->
            path = Path.join(dir, filename)

            case File.read(path) do
              {:ok, content} ->
                case parse_style_file(path, content, source) do
                  {:ok, style} -> [style]
                  {:error, reason} ->
                    Logger.warning("[output_styles] Skipping #{path}: #{reason}")
                    []
                end

              {:error, reason} ->
                Logger.warning("[output_styles] Could not read #{path}: #{inspect(reason)}")
                []
            end
          end)

        {:error, _reason} ->
          []
      end
    else
      []
    end
  end

  defp parse_style_file(file_path, content, source) do
    {frontmatter, body} = split_frontmatter(content)
    basename = file_path |> Path.basename() |> String.replace_suffix(".md", "")

    name = Map.get(frontmatter, "name", basename)
    description = Map.get(frontmatter, "description") || extract_description(body, basename)

    keep_coding_instructions =
      case Map.get(frontmatter, "keep-coding-instructions") do
        true -> true
        "true" -> true
        false -> false
        "false" -> false
        _ -> nil
      end

    if Map.has_key?(frontmatter, "force-for-plugin") do
      Logger.warning(
        "[output_styles] Output style \"#{name}\" has force-for-plugin set, " <>
          "but this option only applies to plugin output styles. Ignoring."
      )
    end

    {:ok,
     %{
       name: name,
       description: description,
       prompt: String.trim(body),
       source: source,
       keep_coding_instructions: keep_coding_instructions
     }}
  end

  # Parse YAML frontmatter between `---` delimiters.
  defp split_frontmatter(content) do
    case Regex.run(~r/\A---\n(.*?)\n---\n?(.*)/ms, content, capture: :all_but_first) do
      [fm_str, body] ->
        {parse_frontmatter(fm_str), body}

      _ ->
        {%{}, content}
    end
  end

  # Minimal YAML parser: handles `key: value` lines only.
  defp parse_frontmatter(fm_str) do
    fm_str
    |> String.split("\n")
    |> Enum.reduce(%{}, fn line, acc ->
      case Regex.run(~r/^([^:]+):\s*(.*)$/, line) do
        [_, key, value] ->
          parsed_value =
            case String.trim(value) do
              "true" -> true
              "false" -> false
              v -> String.trim(v, "\"")
            end

          Map.put(acc, String.trim(key), parsed_value)

        _ ->
          acc
      end
    end)
  end

  # Extract a description from the first non-empty line of the Markdown body.
  defp extract_description(body, style_name) do
    line =
      body
      |> String.split("\n")
      |> Enum.map(&String.trim/1)
      |> Enum.find(&(&1 != "" and not String.starts_with?(&1, "#")))

    line || "Custom #{style_name} output style"
  end
end
