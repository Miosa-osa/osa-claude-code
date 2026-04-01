defmodule ClaudeCode.Utils.SecureStorage.FallbackStorage do
  @moduledoc """
  Composite storage backend: tries a primary backend, falls back to a secondary
  on failure.

  Ported from: src/utils/secureStorage/fallbackStorage.ts

  ## Fallback contract

  * `read_all/1`  — primary result wins when non-empty; secondary is the
    fallback.
  * `write_all/2` — primary write is attempted first. On failure the secondary
    is used. If the secondary succeeds AND the primary previously held data,
    the stale primary entry is deleted so it can't shadow the fresh write on
    the next read (see anthropics/claude-code#30337).
  * `delete/1`    — both backends are deleted; `true` when either succeeds.

  ## Migration on first write to primary

  When the primary previously had no data (`nil`) and a primary write
  succeeds, the secondary entry is deleted. This handles the migration path
  from a container-shared plaintext file to the host's keychain.
  """

  alias ClaudeCode.Utils.SecureStorage

  @type backend_name :: String.t()
  @type storage_data :: SecureStorage.storage_data()

  @type backend :: %{
          name: backend_name(),
          read: (-> {:ok, storage_data()} | {:error, term()}),
          write: (storage_data() -> %{success: boolean(), warning: String.t() | nil}),
          delete: (-> boolean())
        }

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc """
  Create a named descriptor for a fallback composite backend.

  Returns a `backend` map that is compatible with `SecureStorage`'s internal
  dispatch; it is not registered as the active backend automatically — pass
  it to `SecureStorage.with_backend/2` or use it directly.
  """
  @spec new(backend(), backend()) :: backend()
  def new(primary, secondary) do
    %{
      name: "#{primary.name}-with-#{secondary.name}-fallback",
      read: fn -> read_all(primary, secondary) end,
      write: fn data -> write_all(primary, secondary, data) end,
      delete: fn -> delete(primary, secondary) end
    }
  end

  # ---------------------------------------------------------------------------
  # Operations
  # ---------------------------------------------------------------------------

  @doc """
  Read from primary; fall back to secondary when primary returns empty/error.
  """
  @spec read_all(backend(), backend()) :: {:ok, storage_data()} | {:error, term()}
  def read_all(primary, secondary) do
    case primary.read.() do
      {:ok, data} when map_size(data) > 0 ->
        {:ok, data}

      _ ->
        case secondary.read.() do
          {:ok, data} -> {:ok, data}
          _ -> {:ok, %{}}
        end
    end
  end

  @doc """
  Write to primary. On primary failure, write to secondary and optionally
  delete a stale primary entry. Returns `%{success: boolean(), warning: ...}`.
  """
  @spec write_all(backend(), backend(), storage_data()) ::
          %{success: boolean(), warning: String.t() | nil}
  def write_all(primary, secondary, data) do
    # Snapshot primary state BEFORE the write to detect "first write" migration
    primary_data_before =
      case primary.read.() do
        {:ok, d} when map_size(d) > 0 -> d
        _ -> nil
      end

    result = primary.write.(data)

    if result.success do
      # If primary was empty before, we're migrating from secondary — delete
      # the old plaintext entry so the next read goes directly to primary.
      if primary_data_before == nil do
        secondary.delete.()
      end

      result
    else
      fallback = secondary.write.(data)

      if fallback.success do
        # Primary write failed but primary may still hold a stale entry.
        # Delete it so reads don't return the old value (see #30337).
        if primary_data_before != nil do
          primary.delete.()
        end

        %{success: true, warning: fallback.warning}
      else
        %{success: false, warning: nil}
      end
    end
  end

  @doc """
  Delete from both backends. Returns `true` if either deletion succeeded.
  """
  @spec delete(backend(), backend()) :: boolean()
  def delete(primary, secondary) do
    primary_ok = primary.delete.()
    secondary_ok = secondary.delete.()
    primary_ok or secondary_ok
  end
end
