defmodule ClaudeCode.Utils.SecureStorage.KeychainPrefetch do
  @moduledoc """
  Parallel macOS keychain prefetch — fires both keychain reads concurrently at
  startup so the subprocess results are ready before the main flow needs them.

  Ported from: src/utils/secureStorage/keychainPrefetch.ts

  ## Background

  On macOS, each `security find-generic-password` spawn costs ~32 ms. The app
  reads TWO separate keychain entries sequentially (OAuth credentials and the
  legacy API key) — a 65 ms sequential cost on every cold start.

  This module fires both reads in parallel with startup work. By the time the
  auth layer actually needs the values, the OS subprocesses have already
  finished. The prefetch result is stored in the process dictionary and read by
  `ClaudeCode.Utils.SecureStorage` before falling back to a live spawn.

  ## Storage keys (process dictionary)

  * `:keychain_prefetch_oauth`  — `{:ok, data_map}` | `:not_found` | `nil`
  * `:keychain_prefetch_legacy` — `{:ok, api_key_string}` | `:not_found` | `nil`

  `nil` means "prefetch not yet complete"; a concrete value means "we have a
  result (possibly empty)".

  ## Platform guard

  All functions are no-ops on non-macOS systems.
  """

  require Logger

  @prefetch_timeout_ms 10_000

  @type prefetch_result :: {:ok, String.t()} | :not_found | nil

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc """
  Fire both keychain reads in parallel. Non-blocking — returns immediately.
  The results are stored in the process dictionary when the Tasks complete.

  Non-macOS: no-op.
  """
  @spec start() :: :ok
  def start do
    if :os.type() == {:unix, :darwin} do
      oauth_service = credentials_service_name()
      legacy_service = legacy_service_name()
      session_id = self()

      Task.start(fn ->
        oauth_result = spawn_security(oauth_service)
        legacy_result = spawn_security(legacy_service)

        send(session_id, {:keychain_prefetch_done, oauth_result, legacy_result})
      end)
    end

    :ok
  end

  @doc """
  Await completion of the prefetch. Blocks only if the prefetch hasn't
  finished yet. Resolves immediately on non-macOS. Should be called early in
  the startup flow once the parallel work is no longer needed immediately.
  """
  @spec ensure_completed(timeout()) :: :ok
  def ensure_completed(timeout \\ @prefetch_timeout_ms) do
    if :os.type() == {:unix, :darwin} do
      receive do
        {:keychain_prefetch_done, oauth_result, legacy_result} ->
          maybe_prime_cache(:keychain_prefetch_oauth, oauth_result)
          maybe_prime_cache(:keychain_prefetch_legacy, legacy_result)
          :ok
      after
        timeout ->
          Logger.debug("[KeychainPrefetch] timed out waiting for prefetch")
          :ok
      end
    else
      :ok
    end
  end

  @doc """
  Return the legacy API key prefetch result, or `nil` if the prefetch hasn't
  completed yet. `{:ok, value}` means the key was found; `:not_found` means
  the keychain had no entry.
  """
  @spec get_legacy_api_key_result() :: prefetch_result()
  def get_legacy_api_key_result do
    Process.get(:keychain_prefetch_legacy)
  end

  @doc """
  Return the OAuth credentials prefetch result, or `nil` if not yet complete.
  """
  @spec get_oauth_result() :: prefetch_result()
  def get_oauth_result do
    Process.get(:keychain_prefetch_oauth)
  end

  @doc """
  Clear the legacy API key prefetch result so the next live read isn't
  shadowed by a stale prefetch (e.g. after a credential write).
  """
  @spec clear_legacy_api_key() :: :ok
  def clear_legacy_api_key do
    Process.delete(:keychain_prefetch_legacy)
    :ok
  end

  @doc """
  Clear all prefetch results.
  """
  @spec clear() :: :ok
  def clear do
    Process.delete(:keychain_prefetch_oauth)
    Process.delete(:keychain_prefetch_legacy)
    :ok
  end

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  # Suffix used for the OAuth credentials keychain entry.
  # MUST NOT change — it is part of the stored lookup key.
  @credentials_suffix "-credentials"

  defp credentials_service_name do
    base_service_name() <> @credentials_suffix
  end

  defp legacy_service_name do
    base_service_name()
  end

  defp base_service_name do
    # Include a stable hash of the config dir when it differs from the default
    # (maintains backwards compatibility for users with a custom CLAUDE_CONFIG_DIR).
    config_dir = config_home()
    default_dir = Path.join(System.user_home!(), ".claude")

    if config_dir == default_dir or System.get_env("CLAUDE_CONFIG_DIR") == nil do
      "Claude Code"
    else
      hash =
        :crypto.hash(:sha256, config_dir)
        |> Base.encode16(case: :lower)
        |> String.slice(0, 8)

      "Claude Code-#{hash}"
    end
  end

  defp config_home do
    System.get_env("CLAUDE_CONFIG_HOME") ||
      System.get_env("CLAUDE_CONFIG_DIR") ||
      Path.join(System.user_home!(), ".claude")
  end

  defp spawn_security(service_name) do
    username = System.get_env("USER") || System.user_home!() |> Path.basename()

    case System.cmd(
           "security",
           ["find-generic-password", "-a", username, "-w", "-s", service_name],
           stderr_to_stdout: false
         ) do
      {output, 0} ->
        trimmed = String.trim(output)
        if trimmed == "", do: :not_found, else: {:ok, trimmed}

      _ ->
        :not_found
    end
  rescue
    _ -> :not_found
  end

  defp maybe_prime_cache(key, result) do
    # Only write if the slot is still nil (a live read may have already won)
    if Process.get(key) == nil do
      Process.put(key, result)
    end
  end
end
