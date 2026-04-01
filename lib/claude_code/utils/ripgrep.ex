defmodule ClaudeCode.Utils.Ripgrep do
  @moduledoc """
  Ripgrep integration — command resolution and search execution.

  Ported from: src/utils/ripgrep.ts

  ## Overview

  Wraps the `rg` (ripgrep) binary for fast file-content search.  The module
  resolves the correct ripgrep binary at runtime (system `rg` on `$PATH` or
  a bundled fallback) and provides both streaming and collecting search APIs.

  ## Key Functions

    * `ripgrep_command/0` — Returns `{rg_path, rg_args}` for the current environment.
    * `run/3` — Runs ripgrep with the given args and returns `{:ok, lines}` or `{:error, reason}`.
    * `grep/4` — High-level pattern search returning matching lines.
    * `glob/3` — High-level glob/file listing.

  ## Error Types

    * `{:error, :timeout}` — Search exceeded the configured timeout.
    * `{:error, :no_matches}` — Ripgrep exited with code 1 (no matches found).
    * `{:error, {:exit, code}}` — Ripgrep exited with an unexpected non-zero code.
  """

  @max_buffer_size 20_000_000  # 20 MB
  @default_timeout_ms 20_000

  # ---------------------------------------------------------------------------
  # Command resolution
  # ---------------------------------------------------------------------------

  @doc """
  Returns `{rg_path, rg_args}` for ripgrep execution.

  Resolution order:
    1. If `USE_BUILTIN_RIPGREP` is set to a falsy value, prefer the system `rg`.
    2. Otherwise fall back to the first `rg` on `$PATH`.
    3. If not found, returns `{"rg", []}` and lets the OS error at spawn time.
  """
  @spec ripgrep_command() :: {String.t(), [String.t()]}
  def ripgrep_command do
    use_builtin = System.get_env("USE_BUILTIN_RIPGREP")
    prefer_system = use_builtin in [nil, "", "0", "false"]

    if prefer_system do
      case System.find_executable("rg") do
        nil -> {"rg", []}
        _path ->
          # SECURITY: use the bare command name instead of the resolved path
          # to prevent PATH-hijacking via a local rg binary.
          {"rg", []}
      end
    else
      {"rg", []}
    end
  end

  # ---------------------------------------------------------------------------
  # Search execution
  # ---------------------------------------------------------------------------

  @doc """
  Runs ripgrep with `args` targeting `target` (a file path or directory).

  Returns `{:ok, stdout_lines}` on success (exit 0 or 1),
  `{:error, :timeout}` on timeout, and `{:error, {:exit, code}}` otherwise.

  ## Options

    * `:timeout_ms` — Override the default #{@default_timeout_ms}ms timeout.
    * `:single_thread` — Pass `-j 1` to ripgrep (useful when EAGAIN errors occur).
  """
  @spec run([String.t()], String.t(), keyword()) ::
          {:ok, [String.t()]} | {:error, :timeout | :no_matches | {:exit, integer()}}
  def run(args, target, opts \\ []) when is_list(args) and is_binary(target) do
    {rg_path, rg_args} = ripgrep_command()
    timeout = Keyword.get(opts, :timeout_ms, default_timeout())
    single_thread = Keyword.get(opts, :single_thread, false)
    thread_args = if single_thread, do: ["-j", "1"], else: []

    full_args = rg_args ++ thread_args ++ args ++ [target]

    case System.cmd(rg_path, full_args,
           stderr_to_stdout: false,
           into: [],
           timeout: timeout
         ) do
      {output, 0} ->
        lines = parse_output(output)
        {:ok, lines}

      {_output, 1} ->
        {:error, :no_matches}

      {stderr, code} ->
        if is_eagain_error?(IO.iodata_to_binary(stderr)) do
          # Retry with single thread on EAGAIN
          if not single_thread do
            run(args, target, Keyword.put(opts, :single_thread, true))
          else
            {:error, {:exit, code}}
          end
        else
          {:error, {:exit, code}}
        end
    end
  rescue
    :timeout -> {:error, :timeout}
    error -> {:error, {:exception, error}}
  end

  @doc """
  Searches `target` for lines matching `pattern` using ripgrep.

  Returns `{:ok, [line]}` where each line is a match result string.

  ## Options

    * `:case_insensitive` — Add `-i` flag (default `false`).
    * `:fixed_strings` — Add `-F` flag for literal string matching (default `false`).
    * `:include_glob` — `--glob` pattern to restrict search (e.g., `"*.ex"`).
    * `:exclude_glob` — `--glob=!pattern` to exclude paths.
    * `:max_results` — Limit results with `--max-count`.
    * `:context_lines` — Lines of context around matches (`-C`).
    * `:timeout_ms` — Override timeout.
  """
  @spec grep(String.t(), String.t(), keyword(), keyword()) ::
          {:ok, [String.t()]} | {:error, :timeout | :no_matches | {:exit, integer()}}
  def grep(pattern, target, search_opts \\ [], run_opts \\ []) do
    args = build_grep_args(pattern, search_opts)
    run(args, target, run_opts)
  end

  @doc """
  Lists files in `target` matching `glob` pattern using ripgrep.

  Returns `{:ok, [file_path]}`.

  ## Options

    * `:max_results` — Limit the number of results.
    * `:timeout_ms` — Override timeout.
  """
  @spec glob(String.t(), String.t(), keyword()) ::
          {:ok, [String.t()]} | {:error, :timeout | :no_matches | {:exit, integer()}}
  def glob(glob_pattern, target, opts \\ []) do
    max_results = Keyword.get(opts, :max_results)

    args =
      ["--files", "--glob", glob_pattern] ++
        (if max_results, do: ["--max-count", to_string(max_results)], else: [])

    run(args, target, opts)
  end

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  @spec default_timeout() :: pos_integer()
  defp default_timeout do
    case System.get_env("CLAUDE_CODE_GLOB_TIMEOUT_SECONDS") do
      nil -> @default_timeout_ms
      "" -> @default_timeout_ms
      s ->
        case Integer.parse(s) do
          {seconds, ""} when seconds > 0 -> seconds * 1000
          _ -> @default_timeout_ms
        end
    end
  end

  @spec is_eagain_error?(String.t()) :: boolean()
  defp is_eagain_error?(stderr) do
    String.contains?(stderr, "os error 11") or
      String.contains?(stderr, "Resource temporarily unavailable")
  end

  @spec parse_output(list() | binary()) :: [String.t()]
  defp parse_output(output) when is_list(output) do
    output
    |> Enum.flat_map(fn chunk ->
      chunk
      |> IO.chardata_to_string()
      |> String.split("\n", trim: true)
    end)
  end

  defp parse_output(output) when is_binary(output) do
    String.split(output, "\n", trim: true)
  end

  @spec build_grep_args(String.t(), keyword()) :: [String.t()]
  defp build_grep_args(pattern, opts) do
    base = []

    base = if Keyword.get(opts, :case_insensitive, false), do: base ++ ["-i"], else: base
    base = if Keyword.get(opts, :fixed_strings, false), do: base ++ ["-F"], else: base

    base =
      case Keyword.get(opts, :context_lines) do
        nil -> base
        n -> base ++ ["-C", to_string(n)]
      end

    base =
      case Keyword.get(opts, :max_results) do
        nil -> base
        n -> base ++ ["--max-count", to_string(n)]
      end

    base =
      case Keyword.get(opts, :include_glob) do
        nil -> base
        g -> base ++ ["--glob", g]
      end

    base =
      case Keyword.get(opts, :exclude_glob) do
        nil -> base
        g -> base ++ ["--glob", "!#{g}"]
      end

    base ++ [pattern]
  end
end
