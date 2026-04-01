defmodule ClaudeCode.Utils.Plugins.WalkPluginMarkdown do
  @moduledoc """
  Recursive markdown file walker for plugin directories.

  Mirrors `plugins/walkPluginMarkdown.ts`.

  Walks a plugin directory, invoking a callback for each `.md` file found.
  Passes both the full absolute path and a namespace (list of subdirectory
  names relative to the root) to each callback.

  When `stop_at_skill_dir: true`, directories that contain a `SKILL.md` file
  are treated as leaf containers — all `.md` files in that directory are
  collected but subdirectories are NOT recursed into.

  Readdir errors are swallowed with a debug log so one bad directory doesn't
  abort a plugin load.
  """

  require Logger

  @skill_md_re ~r/^skill\.md$/i

  @doc """
  Recursively walk `root_dir`, calling `on_file` for each `.md` file.

  Options:
  - `stop_at_skill_dir` — stop recursing when a `SKILL.md` is found in a dir
  - `log_label` — label used in debug log messages (default `"plugin"`)

  The `on_file` function receives `(full_path, namespace)` where `namespace`
  is a list of subdirectory names from the root to the file's parent.
  """
  @spec walk_plugin_markdown(
          String.t(),
          (String.t(), [String.t()] -> :ok | {:ok, term()}),
          keyword()
        ) :: :ok
  def walk_plugin_markdown(root_dir, on_file, opts \\ [])
      when is_binary(root_dir) and is_function(on_file, 2) do
    stop_at_skill_dir = Keyword.get(opts, :stop_at_skill_dir, false)
    log_label = Keyword.get(opts, :log_label, "plugin")

    scan(root_dir, [], on_file, stop_at_skill_dir, log_label)
  end

  defp scan(dir_path, namespace, on_file, stop_at_skill_dir, log_label) do
    case File.ls(dir_path) do
      {:error, reason} ->
        Logger.error("Failed to scan #{log_label} directory #{dir_path}: #{inspect(reason)}")
        :ok

      {:ok, names} ->
        entries =
          Enum.map(names, fn name ->
            full_path = Path.join(dir_path, name)
            {name, full_path}
          end)

        # If stop_at_skill_dir: check if this directory contains SKILL.md
        is_skill_dir =
          stop_at_skill_dir and
            Enum.any?(entries, fn {name, full_path} ->
              Regex.match?(@skill_md_re, name) and File.regular?(full_path)
            end)

        if is_skill_dir do
          # Skill directory: collect all .md files here, don't recurse
          entries
          |> Enum.filter(fn {name, full_path} ->
            String.ends_with?(String.downcase(name), ".md") and File.regular?(full_path)
          end)
          |> Task.async_stream(fn {_name, full_path} ->
            on_file.(full_path, namespace)
          end, max_concurrency: 8, timeout: 10_000)
          |> Stream.run()
        else
          # Normal directory: recurse into subdirs, collect .md files
          entries
          |> Task.async_stream(fn {name, full_path} ->
            cond do
              File.dir?(full_path) ->
                scan(full_path, namespace ++ [name], on_file, stop_at_skill_dir, log_label)

              File.regular?(full_path) and String.ends_with?(String.downcase(name), ".md") ->
                on_file.(full_path, namespace)

              true ->
                :ok
            end
          end, max_concurrency: 8, timeout: 30_000)
          |> Stream.run()
        end

        :ok
    end
  end
end
