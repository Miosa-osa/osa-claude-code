defmodule ClaudeCode.Utils.SecureStorage.PlainTextStorage do
  @moduledoc """
  Plain-text JSON credential storage — fallback when no platform keychain is
  available.

  Ported from: src/utils/secureStorage/plainTextStorage.ts

  Reads and writes `~/.claude/.credentials.json` (mode 0600). This file is
  separate from the legacy `credentials.json` used by `auth.ex` — it stores
  the full key→value credential map.

  ## Warning

  Credentials are stored unencrypted. This backend emits a warning in the
  `write_all/1` result. Prefer `ClaudeCode.Utils.SecureStorage` which uses
  AES-256-GCM encryption when the platform keychain is unavailable.

  ## API

  * `storage_path/0` — path to the credential file
  * `read_all/0`     — `{:ok, map}` | `{:error, :not_found}` | `{:error, term}`
  * `write_all/1`    — `%{success: boolean(), warning: String.t() | nil}`
  * `delete/0`       — `boolean()`
  """

  require Logger

  @storage_filename ".credentials.json"
  # Plaintext storage mode (owner read/write only)
  @file_mode 0o600

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc """
  Return the path of the plaintext credential JSON file.
  """
  @spec storage_path() :: String.t()
  def storage_path do
    Path.join(config_home(), @storage_filename)
  end

  @doc """
  Read all credentials from the plaintext JSON file.

  Returns `{:ok, map}` on success, `{:error, :not_found}` if the file does
  not exist, or `{:error, reason}` for other failures.
  """
  @spec read_all() :: {:ok, map()} | {:error, :not_found | term()}
  def read_all do
    path = storage_path()

    case File.read(path) do
      {:ok, contents} ->
        case Jason.decode(contents) do
          {:ok, map} when is_map(map) -> {:ok, map}
          {:ok, _} -> {:error, :invalid_format}
          {:error, _} -> {:error, :invalid_json}
        end

      {:error, :enoent} ->
        {:error, :not_found}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Write all credentials to the plaintext JSON file (mode 0600).

  Returns `%{success: true, warning: "Warning: Storing credentials in plaintext."}` on
  success, or `%{success: false, warning: nil}` on failure.
  """
  @spec write_all(map()) :: %{success: boolean(), warning: String.t() | nil}
  def write_all(data) when is_map(data) do
    path = storage_path()

    with :ok <- File.mkdir_p(Path.dirname(path)),
         {:ok, json} <- Jason.encode(data),
         :ok <- File.write(path, json),
         :ok <- File.chmod(path, @file_mode) do
      %{success: true, warning: "Warning: Storing credentials in plaintext."}
    else
      {:error, reason} ->
        Logger.warning("[PlainTextStorage] write failed: #{inspect(reason)}")
        %{success: false, warning: nil}
    end
  rescue
    e ->
      Logger.error("[PlainTextStorage] write exception: #{Exception.message(e)}")
      %{success: false, warning: nil}
  end

  @doc """
  Delete the plaintext credential file.

  Returns `true` when the file was deleted or did not exist; `false` on error.
  """
  @spec delete() :: boolean()
  def delete do
    case File.rm(storage_path()) do
      :ok -> true
      {:error, :enoent} -> true
      {:error, reason} ->
        Logger.warning("[PlainTextStorage] delete failed: #{inspect(reason)}")
        false
    end
  end

  # ---------------------------------------------------------------------------
  # Backend descriptor (for FallbackStorage composition)
  # ---------------------------------------------------------------------------

  @doc """
  Return a backend descriptor map compatible with `FallbackStorage.new/2`.
  """
  @spec backend() :: ClaudeCode.Utils.SecureStorage.FallbackStorage.backend()
  def backend do
    %{
      name: "plaintext",
      read: &read_all/0,
      write: &write_all/1,
      delete: &delete/0
    }
  end

  # ---------------------------------------------------------------------------
  # Private
  # ---------------------------------------------------------------------------

  defp config_home do
    System.get_env("CLAUDE_CONFIG_HOME") ||
      System.get_env("CLAUDE_CONFIG_DIR") ||
      Path.join(System.user_home!(), ".claude")
  end
end
