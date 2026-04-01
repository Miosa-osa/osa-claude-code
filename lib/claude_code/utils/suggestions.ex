defmodule ClaudeCode.Utils.Suggestions do
  @moduledoc """
  Command suggestions: directory completion, shell history completion, and
  command autocomplete.

  Ported from: src/utils/suggestions/ (commandSuggestions.ts,
  directoryCompletion.ts, shellHistoryCompletion.ts)

  ## Overview

  Three completion sources are supported:

    1. **Command suggestions** — fuzzy-match against the slash-command registry.
       Ranking: command name > command parts > aliases > description.

    2. **Directory completion** — list filesystem entries matching a path prefix.
       Used when the user types a path starting with `/`, `~`, or `./`.

    3. **Shell history completion** — scan the user's shell history for
       commands matching the current input prefix. Caches results for 60 seconds
       since history changes only on submit.

  ## Fuzzy Matching

  Command suggestions use a simple token-intersection scoring algorithm:
  lower score = better match (0 = prefix match).
  """

  require Logger

  @shell_history_cache_ttl_ms 60_000
  @max_history_entries 50
  @max_suggestions 10

  # ---------------------------------------------------------------------------
  # Types
  # ---------------------------------------------------------------------------

  @type suggestion_item :: %{
          label: String.t(),
          description: String.t() | nil,
          suffix: String.t() | nil,
          type: :command | :directory | :file | :history
        }

  @type shell_history_match :: %{
          full_command: String.t(),
          suffix: String.t()
        }

  # ---------------------------------------------------------------------------
  # Command suggestions
  # ---------------------------------------------------------------------------

  @doc """
  Return command suggestions matching `query` from the available slash commands.

  `commands` is a list of command maps, each with at least `:name`,
  optionally `:description`, `:aliases`, and `:hidden`.

  Returns a list of `suggestion_item()` ordered by relevance (best first).
  Limited to `@max_suggestions` items.
  """
  @spec get_command_suggestions(String.t(), [map()]) :: [suggestion_item()]
  def get_command_suggestions(query, commands) when is_binary(query) and is_list(commands) do
    # Strip leading slash for matching
    clean_query = String.trim_leading(query, "/") |> String.downcase()

    if clean_query == "" do
      # Return first N visible commands when query is empty
      commands
      |> Enum.reject(&Map.get(&1, :hidden, false))
      |> Enum.take(@max_suggestions)
      |> Enum.map(&command_to_suggestion/1)
    else
      commands
      |> Enum.reject(&Map.get(&1, :hidden, false))
      |> Enum.map(fn cmd -> {score_command(cmd, clean_query), cmd} end)
      |> Enum.reject(fn {score, _} -> score == :no_match end)
      |> Enum.sort_by(fn {score, _} -> score end)
      |> Enum.take(@max_suggestions)
      |> Enum.map(fn {_, cmd} -> command_to_suggestion(cmd) end)
    end
  end

  @doc """
  Return the single best command suggestion for `query`, or `nil`.
  """
  @spec get_best_command_suggestion(String.t(), [map()]) :: suggestion_item() | nil
  def get_best_command_suggestion(query, commands) do
    case get_command_suggestions(query, commands) do
      [best | _] -> best
      [] -> nil
    end
  end

  # ---------------------------------------------------------------------------
  # Directory / file completion
  # ---------------------------------------------------------------------------

  @doc """
  Return directory/file completion suggestions for a path prefix.

  `prefix` should be a partial path (e.g. `"/home/user/proj"` or `"./src/"`).
  Returns entries matching the last component of the prefix.

  Results are sorted: directories first, then files, both alphabetically.
  """
  @spec get_directory_completions(String.t()) :: [suggestion_item()]
  def get_directory_completions(prefix) when is_binary(prefix) do
    expanded = expand_path_prefix(prefix)

    {parent_dir, partial} =
      if String.ends_with?(expanded, "/") do
        {expanded, ""}
      else
        {Path.dirname(expanded), Path.basename(expanded)}
      end

    case File.ls(parent_dir) do
      {:error, _} ->
        []

      {:ok, entries} ->
        entries
        |> Enum.filter(fn name ->
          partial == "" or String.starts_with?(String.downcase(name), String.downcase(partial))
        end)
        |> Enum.sort_by(fn name ->
          full = Path.join(parent_dir, name)
          {if(File.dir?(full), do: 0, else: 1), name}
        end)
        |> Enum.take(@max_suggestions)
        |> Enum.map(fn name ->
          full = Path.join(parent_dir, name)
          is_dir = File.dir?(full)

          %{
            label: name <> if(is_dir, do: "/", else: ""),
            description: nil,
            suffix: if(is_dir, do: "/", else: ""),
            type: if(is_dir, do: :directory, else: :file)
          }
        end)
    end
  end

  @doc """
  Check whether `input` looks like the start of a path (starts with `/`, `~`, or `./`).
  """
  @spec path_prefix?(String.t()) :: boolean()
  def path_prefix?(input) do
    String.starts_with?(input, "/") or
      String.starts_with?(input, "~") or
      String.starts_with?(input, "./")
  end

  # ---------------------------------------------------------------------------
  # Shell history completion
  # ---------------------------------------------------------------------------

  # Module attribute to track the cache; in production this would be an ETS table.
  # Here we use the process dictionary for simplicity (matches the TS module-level var).

  @doc """
  Find the best shell history match for `input`.

  Returns `{:ok, shell_history_match()}` when a match is found, or
  `{:error, :no_match}`.

  Results are cached for `@shell_history_cache_ttl_ms` milliseconds.
  """
  @spec get_shell_history_match(String.t()) ::
          {:ok, shell_history_match()} | {:error, :no_match}
  def get_shell_history_match(input) when is_binary(input) and input != "" do
    commands = get_cached_history_commands()
    lower_input = String.downcase(input)

    match =
      Enum.find(commands, fn cmd ->
        String.starts_with?(String.downcase(cmd), lower_input) and cmd != input
      end)

    case match do
      nil ->
        {:error, :no_match}

      full_command ->
        suffix = String.slice(full_command, String.length(input), byte_size(full_command))
        {:ok, %{full_command: full_command, suffix: suffix}}
    end
  end

  def get_shell_history_match(_), do: {:error, :no_match}

  @doc """
  Prepend `command` to the in-process history cache.

  Called after the user submits a command so the history reflects the latest
  entry without requiring a full reload.
  """
  @spec prepend_to_history_cache(String.t()) :: :ok
  def prepend_to_history_cache(command) when is_binary(command) do
    case get_raw_history_cache() do
      nil ->
        # Cache not yet populated; no-op
        :ok

      {commands, ts} ->
        deduped = [command | Enum.reject(commands, &(&1 == command))]
        store_history_cache(deduped, ts)
        :ok
    end
  end

  @doc """
  Invalidate the shell history cache.
  """
  @spec clear_history_cache() :: :ok
  def clear_history_cache do
    store_history_cache(nil, 0)
    :ok
  end

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  @spec get_cached_history_commands() :: [String.t()]
  defp get_cached_history_commands do
    now = System.monotonic_time(:millisecond)

    case get_raw_history_cache() do
      {commands, ts} when is_list(commands) and now - ts < @shell_history_cache_ttl_ms ->
        commands

      _ ->
        commands = load_shell_history()
        store_history_cache(commands, now)
        commands
    end
  end

  @spec get_raw_history_cache() :: {[String.t()], integer()} | nil
  defp get_raw_history_cache do
    Process.get(:shell_history_cache)
  end

  @spec store_history_cache([String.t()] | nil, integer()) :: :ok
  defp store_history_cache(commands, ts) do
    Process.put(:shell_history_cache, if(commands, do: {commands, ts}, else: nil))
    :ok
  end

  @spec load_shell_history() :: [String.t()]
  defp load_shell_history do
    shell = System.get_env("SHELL") || ""

    history_files =
      cond do
        String.contains?(shell, "zsh") ->
          [
            System.get_env("HISTFILE") || Path.join(System.user_home!(), ".zsh_history"),
            Path.join(System.user_home!(), ".zsh_history")
          ]

        String.contains?(shell, "fish") ->
          [Path.join(System.user_home!(), ".local/share/fish/fish_history")]

        true ->
          [
            System.get_env("HISTFILE") || Path.join(System.user_home!(), ".bash_history"),
            Path.join(System.user_home!(), ".bash_history")
          ]
      end

    history_files
    |> Enum.find(&File.exists?/1)
    |> case do
      nil ->
        []

      path ->
        case File.read(path) do
          {:ok, content} ->
            content
            |> String.split("\n", trim: true)
            |> Enum.filter(&(String.length(&1) > 2))
            |> Enum.reject(&String.starts_with?(&1, "#"))
            |> Enum.reverse()
            |> Enum.uniq()
            |> Enum.take(@max_history_entries)

          _ ->
            []
        end
    end
  rescue
    _ -> []
  end

  @spec score_command(map(), String.t()) :: number() | :no_match
  defp score_command(cmd, query) do
    name = Map.get(cmd, :name, Map.get(cmd, "name", "")) |> to_string() |> String.downcase()
    aliases = Map.get(cmd, :aliases, Map.get(cmd, "aliases", [])) |> Enum.map(&to_string/1)
    description =
      (Map.get(cmd, :description, Map.get(cmd, "description", "")) || "")
      |> to_string()
      |> String.downcase()

    separators = ~r/[:_-]/
    name_parts = Regex.split(separators, name) |> Enum.reject(&(&1 == ""))
    query_parts = Regex.split(separators, query) |> Enum.reject(&(&1 == ""))

    cond do
      # Exact prefix match on full name (highest priority)
      String.starts_with?(name, query) ->
        0 - String.length(name) * 0.01

      # Prefix match on any alias
      Enum.any?(aliases, fn a -> String.starts_with?(String.downcase(a), query) end) ->
        0.5

      # All query parts match name parts
      length(query_parts) > 1 and all_parts_match?(query_parts, name_parts) ->
        1.0

      # Substring match in name
      String.contains?(name, query) ->
        2.0 - String.length(name) * 0.001

      # Match in description
      String.contains?(description, query) ->
        5.0

      true ->
        :no_match
    end
  end

  @spec all_parts_match?([String.t()], [String.t()]) :: boolean()
  defp all_parts_match?(query_parts, name_parts) do
    Enum.all?(query_parts, fn qp ->
      Enum.any?(name_parts, &String.starts_with?(&1, qp))
    end)
  end

  @spec command_to_suggestion(map()) :: suggestion_item()
  defp command_to_suggestion(cmd) do
    name = Map.get(cmd, :name, Map.get(cmd, "name", "")) |> to_string()
    description = Map.get(cmd, :description, Map.get(cmd, "description")) |> to_string_or_nil()

    %{
      label: "/" <> name,
      description: description,
      suffix: nil,
      type: :command
    }
  end

  @spec expand_path_prefix(String.t()) :: String.t()
  defp expand_path_prefix(prefix) do
    cond do
      String.starts_with?(prefix, "~/") ->
        Path.expand(prefix)

      String.starts_with?(prefix, "~") ->
        Path.expand(prefix)

      true ->
        prefix
    end
  end

  @spec to_string_or_nil(String.t() | nil) :: String.t() | nil
  defp to_string_or_nil(nil), do: nil
  defp to_string_or_nil(""), do: nil
  defp to_string_or_nil(s) when is_binary(s), do: s
  defp to_string_or_nil(other), do: to_string(other)
end
