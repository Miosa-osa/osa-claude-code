defmodule ClaudeCode.Utils.Plugins.GitAvailability do
  @moduledoc """
  Git availability check with session-level memoization.

  Mirrors `plugins/gitAvailability.ts`.

  Checks whether `git` is present on PATH. The result is cached in
  `persistent_term` for the lifetime of the process so repeated calls
  within a session do not re-run the PATH search.

  On macOS, `/usr/bin/git` is an xcrun shim that exists on PATH even without
  Xcode CLT installed. If a git invocation fails with an xcrun error, callers
  should call `mark_git_unavailable/0` so subsequent `check_git_available/0`
  calls return `false` without re-probing.
  """

  @persistent_key {__MODULE__, :git_available}

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc """
  Return `true` if `git` is found on PATH.

  Memoized via `persistent_term` — only probes PATH once per VM lifetime.
  """
  @spec check_git_available() :: boolean()
  def check_git_available do
    case :persistent_term.get(@persistent_key, :not_set) do
      :not_set ->
        result = is_command_available("git")
        :persistent_term.put(@persistent_key, result)
        result

      cached ->
        cached
    end
  end

  @doc """
  Force `check_git_available/0` to return `false` for the rest of the session.

  Call when a git invocation fails in a way that indicates the binary exists
  on PATH but cannot actually run (e.g., macOS xcrun shim without Xcode CLT).
  """
  @spec mark_git_unavailable() :: :ok
  def mark_git_unavailable do
    :persistent_term.put(@persistent_key, false)
    :ok
  end

  @doc "Clear the cached git availability result (for testing)."
  @spec clear_git_availability_cache() :: :ok
  def clear_git_availability_cache do
    :persistent_term.erase(@persistent_key)
    :ok
  rescue
    _ -> :ok
  end

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  defp is_command_available(command) do
    case System.find_executable(command) do
      nil -> false
      _path -> true
    end
  end
end
