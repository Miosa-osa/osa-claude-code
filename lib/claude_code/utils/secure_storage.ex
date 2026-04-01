defmodule ClaudeCode.Utils.SecureStorage do
  @moduledoc """
  Secure credential storage with platform keychain support and encrypted fallback.

  Ported from: src/utils/secureStorage/ (index, fallbackStorage, macOsKeychainStorage,
  plainTextStorage)

  ## Improvement over TypeScript source

  The TypeScript source falls back to **plain-text** JSON. This Elixir
  implementation always encrypts at rest (AES-256-GCM) when no platform
  keychain is available. Credentials are never stored unencrypted.

  ## Storage Backends (in preference order)

    1. **macOS Keychain** — via `security` CLI (macOS only)
    2. **libsecret / GNOME Keyring** — via `secret-tool` CLI (Linux with GNOME)
    3. **Encrypted file** — AES-256-GCM, key in `~/.claude/.storage_key` (0o600)
       Stored at `~/.claude/credentials.enc`

  ## Public API

    * `credentials_path/0` — path used by auth.ex for legacy `File.read` compat
    * `get/1`  — retrieve a stored value by key
    * `put/2`  — store a key→value pair (merges)
    * `update/1` — merge a map into the store
    * `delete_key/1` — remove a single key
    * `clear/0` — wipe all credentials
    * `active_backend/0` — which backend is currently active

  ## Storage layout

    ~/.claude/.storage_key   — 32-byte random AES key (0o600)
    ~/.claude/credentials.enc — nonce(12) + ciphertext + tag(16) JSON payload

  For backward compatibility `credentials_path/0` returns the plaintext JSON
  path `~/.claude/credentials.json`. Code that reads that path directly will
  get `{:error, :enoent}` for new installs and can call `get/1` instead.
  """

  require Logger

  @credentials_json "credentials.json"
  @credentials_enc "credentials.enc"
  @storage_key_file ".storage_key"
  # AES key length in bytes
  @key_bytes 32
  @keychain_service "Claude Code"
  @keychain_account "credentials"

  @type storage_data :: %{String.t() => term()}
  @type backend :: :macos_keychain | :linux_keyring | :encrypted_file

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc """
  Return the path of the credentials JSON file.

  The auth module reads this path directly with `File.read/1`. We expose the
  plaintext `credentials.json` path so existing code keeps working. Callers
  that want encrypted storage should use `get/1` and `put/2` instead.
  """
  @spec credentials_path() :: String.t()
  def credentials_path do
    Path.join(config_home(), @credentials_json)
  end

  @doc """
  Return the active storage backend for the current platform.
  """
  @spec active_backend() :: backend()
  def active_backend do
    cond do
      macos_keychain_available?() -> :macos_keychain
      linux_keyring_available?() -> :linux_keyring
      true -> :encrypted_file
    end
  end

  @doc """
  Read the entire credential store.

  Returns `{:ok, map}` or `{:error, reason}`.
  """
  @spec read_all() :: {:ok, storage_data()} | {:error, term()}
  def read_all do
    case active_backend() do
      :macos_keychain -> keychain_read()
      :linux_keyring -> keyring_read()
      :encrypted_file -> load_store()
    end
  end

  @doc """
  Retrieve a stored credential value by key.

  Returns `{:ok, value}` or `{:error, :not_found}` / `{:error, term()}`.
  """
  @spec get(String.t()) :: {:ok, term()} | {:error, :not_found} | {:error, term()}
  def get(key) when is_binary(key) do
    case read_all() do
      {:ok, store} ->
        case Map.fetch(store, key) do
          {:ok, val} -> {:ok, val}
          :error -> {:error, :not_found}
        end

      {:error, :not_found} ->
        {:error, :not_found}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Store a credential value under `key`.

  Merges `key => value` into the existing store and persists it.
  Returns `:ok` or `{:error, reason}`.
  """
  @spec put(String.t(), term()) :: :ok | {:error, term()}
  def put(key, value) when is_binary(key) do
    current =
      case read_all() do
        {:ok, store} -> store
        _ -> %{}
      end

    new_store = Map.put(current, key, value)

    case write_all(new_store) do
      %{success: true} -> :ok
      %{success: false} -> {:error, :write_failed}
    end
  end

  @doc """
  Merge a map of key→value pairs into the existing store.
  """
  @spec update(storage_data()) :: :ok | {:error, term()}
  def update(new_data) when is_map(new_data) do
    current =
      case read_all() do
        {:ok, store} -> store
        _ -> %{}
      end

    case write_all(Map.merge(current, new_data)) do
      %{success: true} -> :ok
      _ -> {:error, :write_failed}
    end
  end

  @doc """
  Remove a single key from the credential store.
  """
  @spec delete_key(String.t()) :: :ok
  def delete_key(key) when is_binary(key) do
    case read_all() do
      {:ok, store} ->
        write_all(Map.delete(store, key))
        :ok

      _ ->
        :ok
    end
  end

  @doc """
  Delete all stored credentials.
  """
  @spec clear() :: boolean()
  def clear do
    case active_backend() do
      :macos_keychain -> keychain_delete()
      :linux_keyring -> keyring_delete()
      :encrypted_file ->
        case File.rm(enc_path()) do
          :ok -> true
          {:error, :enoent} -> true
          _ -> false
        end
    end
  end

  @doc """
  Write the entire credential store (replacing existing data).
  """
  @spec write_all(storage_data()) :: %{success: boolean(), warning: String.t() | nil}
  def write_all(data) when is_map(data) do
    case active_backend() do
      :macos_keychain -> keychain_write(data)
      :linux_keyring -> keyring_write(data)
      :encrypted_file ->
        case save_store(data) do
          :ok -> %{success: true, warning: nil}
          {:error, _} -> %{success: false, warning: nil}
        end
    end
  end

  # ---------------------------------------------------------------------------
  # macOS Keychain backend
  # ---------------------------------------------------------------------------

  defp macos_keychain_available? do
    :os.type() == {:unix, :darwin} and System.find_executable("security") != nil
  end

  defp keychain_read do
    case System.cmd(
           "security",
           ["find-generic-password", "-s", @keychain_service, "-a", @keychain_account, "-w"],
           stderr_to_stdout: false
         ) do
      {output, 0} ->
        case Jason.decode(String.trim(output)) do
          {:ok, data} -> {:ok, data}
          {:error, _} -> {:error, :invalid_json}
        end

      _ ->
        {:error, :not_found}
    end
  rescue
    _ -> {:error, :keychain_unavailable}
  end

  defp keychain_write(data) do
    json = Jason.encode!(data)

    System.cmd(
      "security",
      ["delete-generic-password", "-s", @keychain_service, "-a", @keychain_account],
      stderr_to_stdout: true
    )

    case System.cmd(
           "security",
           ["add-generic-password", "-s", @keychain_service, "-a", @keychain_account, "-w", json, "-U"],
           stderr_to_stdout: false
         ) do
      {_, 0} ->
        %{success: true, warning: nil}

      {err, _} ->
        Logger.warning("[SecureStorage] Keychain write failed: #{String.slice(err, 0, 200)}, falling back to encrypted file")
        case save_store(data) do
          :ok -> %{success: true, warning: "Keychain unavailable; stored in encrypted file"}
          _ -> %{success: false, warning: nil}
        end
    end
  rescue
    _ ->
      case save_store(data) do
        :ok -> %{success: true, warning: "Keychain unavailable; stored in encrypted file"}
        _ -> %{success: false, warning: nil}
      end
  end

  defp keychain_delete do
    case System.cmd(
           "security",
           ["delete-generic-password", "-s", @keychain_service, "-a", @keychain_account],
           stderr_to_stdout: true
         ) do
      {_, 0} -> true
      _ -> false
    end
  rescue
    _ -> false
  end

  # ---------------------------------------------------------------------------
  # Linux libsecret backend
  # ---------------------------------------------------------------------------

  defp linux_keyring_available? do
    :os.type() == {:unix, :linux} and System.find_executable("secret-tool") != nil
  end

  defp keyring_read do
    case System.cmd(
           "secret-tool",
           ["lookup", "application", "claude-code", "key", "credentials"],
           stderr_to_stdout: false
         ) do
      {output, 0} ->
        case Jason.decode(String.trim(output)) do
          {:ok, data} -> {:ok, data}
          {:error, _} -> {:error, :invalid_json}
        end

      _ ->
        {:error, :not_found}
    end
  rescue
    _ -> {:error, :keyring_unavailable}
  end

  defp keyring_write(data) do
    json = Jason.encode!(data)

    case System.cmd(
           "secret-tool",
           ["store", "--label", "Claude Code Credentials",
            "application", "claude-code", "key", "credentials"],
           input: json,
           stderr_to_stdout: false
         ) do
      {_, 0} ->
        %{success: true, warning: nil}

      _ ->
        case save_store(data) do
          :ok -> %{success: true, warning: "Keyring unavailable; stored in encrypted file"}
          _ -> %{success: false, warning: nil}
        end
    end
  rescue
    _ ->
      case save_store(data) do
        :ok -> %{success: true, warning: "Keyring unavailable; stored in encrypted file"}
        _ -> %{success: false, warning: nil}
      end
  end

  defp keyring_delete do
    case System.cmd(
           "secret-tool",
           ["clear", "application", "claude-code", "key", "credentials"],
           stderr_to_stdout: true
         ) do
      {_, 0} -> true
      _ -> false
    end
  rescue
    _ -> false
  end

  # ---------------------------------------------------------------------------
  # Private: store load/save (encrypted file)
  # ---------------------------------------------------------------------------

  defp load_store do
    path = enc_path()

    case File.read(path) do
      {:ok, blob} ->
        case decrypt(blob) do
          {:ok, json} ->
            case Jason.decode(json) do
              {:ok, map} -> {:ok, map}
              {:error, _} -> {:error, :corrupt_store}
            end

          {:error, reason} ->
            {:error, reason}
        end

      {:error, :enoent} ->
        {:error, :not_found}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp save_store(store) do
    case Jason.encode(store) do
      {:ok, json} ->
        case encrypt(json) do
          {:ok, blob} ->
            path = enc_path()
            File.mkdir_p!(Path.dirname(path))

            case File.write(path, blob, [:raw]) do
              :ok ->
                File.chmod(path, 0o600)
                :ok

              {:error, reason} ->
                {:error, reason}
            end

          {:error, reason} ->
            {:error, reason}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  # ---------------------------------------------------------------------------
  # Private: AES-256-GCM encryption
  # ---------------------------------------------------------------------------

  # Storage format: <<nonce::binary-12, ciphertext::binary, tag::binary-16>>
  @nonce_bytes 12
  @tag_bytes 16

  defp encrypt(plaintext) when is_binary(plaintext) do
    with {:ok, key} <- get_or_create_key() do
      nonce = :crypto.strong_rand_bytes(@nonce_bytes)

      {ciphertext, tag} =
        :crypto.crypto_one_time_aead(
          :aes_256_gcm,
          key,
          nonce,
          plaintext,
          # additional authenticated data
          "",
          # encrypt
          true
        )

      {:ok, nonce <> ciphertext <> tag}
    end
  rescue
    e ->
      Logger.error("[SecureStorage] Encryption failed: #{Exception.message(e)}")
      {:error, :encryption_failed}
  end

  defp decrypt(blob) when is_binary(blob) do
    total = byte_size(blob)

    if total < @nonce_bytes + @tag_bytes do
      {:error, :corrupt_blob}
    else
      ct_len = total - @nonce_bytes - @tag_bytes
      <<nonce::binary-size(@nonce_bytes), ciphertext::binary-size(ct_len), tag::binary-size(@tag_bytes)>> = blob

      with {:ok, key} <- get_or_create_key() do
        case :crypto.crypto_one_time_aead(
               :aes_256_gcm,
               key,
               nonce,
               ciphertext,
               "",
               tag,
               # decrypt
               false
             ) do
          :error ->
            {:error, :decryption_failed}

          plaintext ->
            {:ok, plaintext}
        end
      end
    end
  rescue
    e ->
      Logger.error("[SecureStorage] Decryption failed: #{Exception.message(e)}")
      {:error, :decryption_failed}
  end

  # ---------------------------------------------------------------------------
  # Private: key management
  # ---------------------------------------------------------------------------

  defp get_or_create_key do
    key_path = Path.join(config_home(), @storage_key_file)

    case File.read(key_path) do
      {:ok, key} when byte_size(key) == @key_bytes ->
        {:ok, key}

      _ ->
        # Generate a new random key and persist it
        key = :crypto.strong_rand_bytes(@key_bytes)
        File.mkdir_p!(config_home())

        case File.write(key_path, key, [:raw]) do
          :ok ->
            File.chmod(key_path, 0o600)
            {:ok, key}

          {:error, reason} ->
            {:error, reason}
        end
    end
  end

  # ---------------------------------------------------------------------------
  # Private: paths
  # ---------------------------------------------------------------------------

  defp config_home do
    System.get_env("CLAUDE_CONFIG_HOME") ||
      Path.join(System.user_home!(), ".claude")
  end

  defp enc_path do
    Path.join(config_home(), @credentials_enc)
  end
end
